import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/player/tv_player_controller.dart';
import '../core/app_info.dart';
import '../core/debug/diagnostics.dart';
import '../core/settings/preferences.dart';
import '../core/tv/models.dart';
import '../core/tv/tv_store.dart';

class SettingsPage extends StatefulWidget {
  final TvStore store;
  final TvPlayerController player;
  const SettingsPage({super.key, required this.store, required this.player});
  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  // 设置页使用一个固定的焦点接收全部遥控器按键。列表项只负责绘制和
  // 触摸点击，不参与 Flutter 的焦点遍历，避免 Android TV 把焦点留在
  // AppBar 返回按钮或 ListTile 上后，页面按上下键没有反应。
  final _focusNode = FocusNode(debugLabel: 'legacytv-settings-remote');
  final _scrollController = ScrollController();
  int _selectedIndex = 0;
  String? _notice;
  Timer? _noticeTimer;
  DateTime? _lastBackAt;
  TvStore get store => widget.store;
  TvPlayerController get player => widget.player;

  @override
  void initState() {
    super.initState();
    store.addListener(_refresh);
    player.addListener(_refresh);
    player.autoRetry = TvPreferences.autoRetry;
    WidgetsBinding.instance.addPostFrameCallback((_) => _focusNode.requestFocus());
  }

  void _refresh() { if (mounted) setState(() {}); }

  @override
  void dispose() {
    _noticeTimer?.cancel();
    store.removeListener(_refresh);
    player.removeListener(_refresh);
    _focusNode.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  KeyEventResult _dispatchKey(LogicalKeyboardKey key) {
    if (key == LogicalKeyboardKey.arrowUp) {
      _moveSelection(-1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      _moveSelection(1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.select ||
        key == LogicalKeyboardKey.numpadEnter ||
        key == LogicalKeyboardKey.gameButtonA ||
        key == LogicalKeyboardKey.space) {
      unawaited(_activateSelected());
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape ||
        key == LogicalKeyboardKey.goBack ||
        key == LogicalKeyboardKey.browserBack ||
        key == LogicalKeyboardKey.backspace ||
        key == LogicalKeyboardKey.arrowLeft) {
      _popOnce();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _popOnce() {
    final now = DateTime.now();
    final lastBack = _lastBackAt;
    if (lastBack != null && now.difference(lastBack) < const Duration(milliseconds: 250)) return;
    _lastBackAt = now;
    if (mounted && Navigator.of(context).canPop()) Navigator.of(context).pop();
  }

  void _moveSelection(int delta) {
    setState(() => _selectedIndex = (_selectedIndex + delta + 5) % 5);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scrollController.hasClients) return;
      final target = (_selectedIndex * 76.0).clamp(0.0, _scrollController.position.maxScrollExtent).toDouble();
      _scrollController.animateTo(target, duration: const Duration(milliseconds: 120), curve: Curves.easeOut);
    });
  }

  /// Flutter 3.13 在部分 Android 4.4 输入设备上仍通过旧 RawKeyboard
  /// 分发事件。设置页只使用这个兼容入口，避免新旧回调同时绑定时
  /// 一次按键被执行两次。
  KeyEventResult _onRawKey(FocusNode node, RawKeyEvent event) {
    // 旧 RawKeyboard 将长按重复也表示为 RawKeyDownEvent；没有单独的
    // RawKeyRepeatEvent 类型，因此这里同时兼容首个按下和重复按下。
    if (event is! RawKeyDownEvent) return KeyEventResult.ignored;
    return _dispatchKey(event.logicalKey);
  }

  Future<void> _activateSelected() async {
    _focusNode.requestFocus();
    switch (_selectedIndex) {
      case 0:
        final ids = store.registry.ids;
        if (ids.isNotEmpty) await store.selectProvider(ids[(ids.indexOf(store.provider.id) + 1) % ids.length]);
        _showNotice('当前 Provider：${store.provider.title}');
        break;
      case 1:
        await store.setQuality(store.quality == TvQuality.high ? TvQuality.standard : TvQuality.high);
        _showNotice('清晰度：${store.quality.label}');
        break;
      case 2:
        store.setAutoRetry(!store.autoRetry);
        player.autoRetry = store.autoRetry;
        _showNotice(store.autoRetry ? '已开启自动重试' : '已关闭自动重试');
        break;
      case 3:
        await store.clearProgramCache();
        _showNotice('节目单缓存已清理');
        break;
      case 4:
        if (store.isCatchup) { await store.returnToLive(); _showNotice('已返回直播'); } else { _showNotice('当前已经是直播'); }
        break;
    }
  }

  void _showNotice(String message) {
    if (!mounted) return;
    _noticeTimer?.cancel();
    setState(() => _notice = message);
    _noticeTimer = Timer(const Duration(seconds: 2), () { if (mounted) setState(() => _notice = null); });
  }

  @override
  Widget build(BuildContext context) => PopScope(
        // 系统 Back 由 PopScope 统一拦截，遥控器按键仍由 _onRawKey 处理。
        // 两条路径都只返回电视页这一层，不会穿透到根页面退出应用。
        canPop: false,
        onPopInvoked: (didPop) {
          if (!didPop) _popOnce();
        },
        child: Scaffold(
        backgroundColor: const Color(0xff101010),
        // 返回键由页面的统一焦点处理，AppBar 不再放置可抢焦点的按钮。
        appBar: AppBar(
          automaticallyImplyLeading: false,
          title: const Text('设置'),
          backgroundColor: const Color(0xff171717),
          actions: const [
            Padding(
              padding: EdgeInsets.only(right: 42),
              child: Center(child: Text('返回键关闭', style: TextStyle(color: Colors.white54, fontSize: 16))),
            ),
          ],
        ),
        body: Focus(
          autofocus: true,
          focusNode: _focusNode,
          onKey: _onRawKey,
          child: ExcludeFocus(
            child: Stack(children: [
              ListView(
                controller: _scrollController,
                padding: const EdgeInsets.fromLTRB(56, 28, 56, 40),
                children: [
                  const Text('可操作设置', style: TextStyle(color: Colors.lightBlueAccent, fontSize: 18)),
                  _actionItem(0, 'Provider', store.provider.title, Icons.public),
                  _actionItem(1, '清晰度', store.quality.label, Icons.high_quality),
                  _actionItem(2, '自动重试', store.autoRetry ? '开启' : '关闭', Icons.refresh),
                  _actionItem(3, '节目单缓存', '按 OK 清理', Icons.delete_outline),
                  _actionItem(4, '播放位置', store.isCatchup ? '返回直播' : '当前为直播', Icons.live_tv),
                  const SizedBox(height: 28),
                  const Text('状态', style: TextStyle(color: Colors.lightBlueAccent, fontSize: 18)),
                  _statusItem('解码方式', '软件解码（IJK/FFmpeg）'),
                  _statusItem('解码调优', player.codecTuning),
                  _statusItem('输入缓冲', '${(player.maxBufferBytes / (1024 * 1024)).round()} MiB'),
                  _statusItem('当前画面', player.resolution == Size.zero ? '等待首帧' : '${player.resolution.width.toInt()} × ${player.resolution.height.toInt()}'),
                  _statusItem('目标画质', store.quality == TvQuality.high ? '1080p（1920 × 1080）' : '720p（1280 × 720）'),
                  _statusItem('播放状态', _stateLabel(player.state)),
                  _statusItem('诊断', player.diagnosis),
                  _statusItem('缓冲状态', player.buffering ? '缓冲中 (${player.bufferPercent}%)' : '正常'),
                  _statusItem(
                    '解码/输出帧率',
                    deepDiagnosticsEnabled ? '${player.videoDecodeFps.toStringAsFixed(1)} / ${player.videoOutputFps.toStringAsFixed(1)} fps' : '正式构建关闭',
                  ),
                  if (deepDiagnosticsEnabled) ...[
                    _statusItem('视频指标接口', player.videoMetricsSupported ? '可用' : '旧内核未提供有效帧率'),
                    _statusItem('丢帧率', player.dropFrameRate.toStringAsFixed(1)),
                    _statusItem('视频缓存', '${player.videoCachedPackets ?? 0} 包 / ${player.videoCachedBytes ?? 0} 字节'),
                    _statusItem('音频缓存', '${player.audioCachedPackets ?? 0} 包 / ${player.audioCachedBytes ?? 0} 字节'),
                    _statusItem('视频解码器', '${player.videoDecoder ?? '未知'}'),
                  ],
                  _statusItem('HLS 清单失败', '${player.hlsProxy?.consecutiveManifestFailures ?? 0} 次连续失败'),
                  _statusItem('当前频道', store.current?.name ?? '未选择'),
                  _statusItem('当前节目', store.currentProgram?.title ?? '未获取'),
                  _statusItem('节目单', '${store.programs.length} 项'),
                  _statusItem('局域网调试接口', '端口 10381'),
                  _statusItem('版本', '$legacyVersionName+$legacyVersionCode'),
                  _statusItem('ABI', 'armeabi-v7a / arm64-v8a 分包'),
                  _statusItem('深度诊断', deepDiagnosticsEnabled ? '构建时已开启' : '正式包已关闭'),
                  const SizedBox(height: 30),
                  const Text('上下选择 · OK 执行 · 返回关闭', style: TextStyle(color: Colors.white54, fontSize: 17)),
                ],
              ),
              if (_notice != null)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 30,
                  child: Center(
                    child: DecoratedBox(
                      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10)),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 12),
                        child: Text(_notice!, style: const TextStyle(color: Colors.black, fontSize: 18)),
                      ),
                    ),
                  ),
                ),
            ]),
          ),
        ),
      ));

  Widget _actionItem(int index, String title, String value, IconData icon) => AnimatedContainer(
        duration: const Duration(milliseconds: 100),
        margin: const EdgeInsets.symmetric(vertical: 4),
        decoration: BoxDecoration(color: _selectedIndex == index ? Colors.white : const Color(0xff1c1c1c), borderRadius: BorderRadius.circular(10)),
        child: ListTile(
          leading: Icon(icon, color: _selectedIndex == index ? Colors.black87 : Colors.white70),
          title: Text(title, style: TextStyle(color: _selectedIndex == index ? Colors.black : Colors.white, fontSize: 21)),
          trailing: Text(value, style: TextStyle(color: _selectedIndex == index ? Colors.black54 : Colors.white60, fontSize: 18)),
          onTap: () { setState(() => _selectedIndex = index); unawaited(_activateSelected()); },
        ),
      );

  Widget _statusItem(String title, String value) => Padding(padding: const EdgeInsets.symmetric(vertical: 10), child: Row(children: [Text(title, style: const TextStyle(color: Colors.white, fontSize: 20)), const Spacer(), Text(value, style: const TextStyle(color: Colors.white60, fontSize: 18))]));

  String _stateLabel(TvPlaybackState state) {
    switch (state) {
      case TvPlaybackState.loading: return '连接中';
      case TvPlaybackState.playing: return '播放中';
      case TvPlaybackState.completed: return '已结束';
      case TvPlaybackState.error: return '播放失败';
      case TvPlaybackState.idle: return '待机';
    }
  }
}
