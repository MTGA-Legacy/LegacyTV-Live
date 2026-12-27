import 'dart:async';

import 'package:fijkplayer_ijkfix/fijkplayer_ijkfix.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/navigation/tv_back_policy.dart';
import '../core/navigation/tv_exit_coordinator.dart';
import '../core/player/tv_player_controller.dart';
import '../core/tv/models.dart';
import '../core/tv/tv_store.dart';
import 'settings_page.dart';

class TvPage extends StatefulWidget {
  final TvStore tvStore;
  final TvPlayerController player;

  const TvPage({super.key, required this.tvStore, required this.player});

  @override
  State<TvPage> createState() => _TvPageState();
}

class _TvPageState extends State<TvPage> {
  final _focusNode = FocusNode();
  final _panelScrollController = ScrollController();
  final _programScrollController = ScrollController();
  bool _panelVisible = false;
  int _panelIndex = 0;
  bool _programPanelVisible = false;
  int _programIndex = 0;
  TvChannel? _lastChannel;
  Timer? _hideInfoTimer;
  Timer? _progressTimer;
  bool _showInfo = true;
  bool _backInFlight = false;
  DateTime? _lastBackAt;
  String? _notice;
  Timer? _noticeTimer;
  late final _exitCoordinator = TvExitCoordinator(
    stopRefreshing: () async => store.pauseBackgroundRefresh(),
    stopPlayer: player.disposePlayer,
    exitPlatform: () => SystemNavigator.pop(),
  );

  TvStore get store => widget.tvStore;
  TvPlayerController get player => widget.player;

  @override
  void initState() {
    super.initState();
    store.addListener(_onStoreChanged);
    player.addListener(_onPlayerChanged);
    _focusNode.requestFocus();
    _progressTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && store.programs.isNotEmpty) setState(() {});
    });
    unawaited(store.load());
  }

  void _onStoreChanged() {
    final channel = store.current;
    final stream = store.stream;
    player.autoRetry = store.autoRetry;
    if (channel != null && channel != _lastChannel) {
      _lastChannel = channel;
      _showInfo = true;
      _hideInfoTimer?.cancel();
      _hideInfoTimer = Timer(const Duration(seconds: 4), () {
        if (mounted) setState(() => _showInfo = false);
      });
    }
    if (stream == null && store.streamNeedsRestart) {
      // 地址请求期间立即清理旧的 IJK 实例，避免新地址尚未首帧时仍显示
      // 上一个频道的画面和声音。
      unawaited(player.resetForStreamChange());
    }
    final canStartPendingStream = stream != null &&
        store.resolving &&
        store.streamNeedsRestart &&
        store.lastResolveResult == 'cached_pending';
    if (stream != null && (!store.resolving || canStartPendingStream)) {
      // 直播令牌会周期性刷新，但刷新地址不等于切台。只在 Store 明确要求
      // 重建（切台、清晰度、回看、恢复前台）时重新初始化 IJK。
      final shouldRestart = store.streamNeedsRestart || store.replayAfterResume;
      if (shouldRestart) {
        store.consumeStreamRestart();
        unawaited(player.play(stream));
      }
    }
    if (mounted) setState(() {});
  }

  void _onPlayerChanged() {
    if (player.state == TvPlaybackState.completed) store.finishCatchup();
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _hideInfoTimer?.cancel();
    _noticeTimer?.cancel();
    _progressTimer?.cancel();
    store.removeListener(_onStoreChanged);
    player.removeListener(_onPlayerChanged);
    _focusNode.dispose();
    _panelScrollController.dispose();
    _programScrollController.dispose();
    super.dispose();
  }

  void _openPanel() {
    if (store.channels.isEmpty) return;
    final currentIndex = store.channels.indexOf(store.current ?? store.channels.first);
    setState(() {
      _panelIndex = currentIndex < 0 ? 0 : currentIndex;
      _panelVisible = true;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _scrollPanelToSelection());
  }

  void _selectPanelChannel() {
    if (store.channels.isEmpty) return;
    final index = _panelIndex.clamp(0, store.channels.length - 1).toInt();
    final channel = store.channels[index];
    setState(() => _panelVisible = false);
    unawaited(store.select(channel));
  }

  void _openProgramPanel() {
    if (store.programs.isEmpty) {
      _showNotice('节目单暂不可用，正在重试');
      unawaited(store.retryPrograms());
      return;
    }
    final current = store.currentProgram;
    final entries = _programEntries;
    final index = current == null ? 0 : entries.indexWhere((entry) => entry.program == current);
    setState(() {
      _programIndex = index < 0 ? 0 : index;
      _programPanelVisible = true;
      _panelVisible = false;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _scrollProgramToSelection());
  }

  void _selectProgram() {
    final entries = _programEntries;
    if (entries.isEmpty) return;
    final index = _programIndex.clamp(0, entries.length - 1).toInt();
    final program = entries[index].program;
    // 层级节目单可能包含没有播放时间的分组节点。它们只是导航项，
    // 不能交给回看解析；保持面板打开，避免按 OK 后页面无响应。
    if (program.start == null) {
      _showNotice(program.children.isEmpty ? '该节目没有可用回看时间' : '请选择下级节目');
      return;
    }
    setState(() => _programPanelVisible = false);
    unawaited(store.playProgram(program));
  }

  void _scrollPanelToSelection() {
    if (!_panelVisible || !_panelScrollController.hasClients || store.channels.isEmpty) return;
    final itemHeight = 62.0;
    final viewport = _panelScrollController.position.viewportDimension;
    final entryIndex = _channelEntries.indexWhere((entry) => entry.channelIndex == _panelIndex);
    final target = ((entryIndex < 0 ? 0 : entryIndex) * itemHeight) - (viewport - itemHeight) / 2;
    final max = _panelScrollController.position.maxScrollExtent;
    _panelScrollController.animateTo(target.clamp(0.0, max), duration: const Duration(milliseconds: 140), curve: Curves.easeOut);
  }

  void _scrollProgramToSelection() {
    if (!_programPanelVisible || !_programScrollController.hasClients || _programEntries.isEmpty) return;
    const itemHeight = 64.0;
    final viewport = _programScrollController.position.viewportDimension;
    final target = (_programIndex * itemHeight) - (viewport - itemHeight) / 2;
    _programScrollController.animateTo(target.clamp(0.0, _programScrollController.position.maxScrollExtent), duration: const Duration(milliseconds: 140), curve: Curves.easeOut);
  }

  KeyEventResult _onRawKey(FocusNode node, RawKeyEvent event) {
    if (event is! RawKeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowUp) {
      if (_programPanelVisible) {
        final count = _programEntries.length;
        if (count == 0) return KeyEventResult.handled;
        setState(() => _programIndex = (_programIndex - 1 + count) % count);
        WidgetsBinding.instance.addPostFrameCallback((_) => _scrollProgramToSelection());
      } else if (_panelVisible) {
        setState(() => _panelIndex = (_panelIndex - 1 + store.channels.length) % store.channels.length);
        WidgetsBinding.instance.addPostFrameCallback((_) => _scrollPanelToSelection());
      } else {
        unawaited(_switchChannel(-1));
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowDown) {
      if (_programPanelVisible) {
        final count = _programEntries.length;
        if (count == 0) return KeyEventResult.handled;
        setState(() => _programIndex = (_programIndex + 1) % count);
        WidgetsBinding.instance.addPostFrameCallback((_) => _scrollProgramToSelection());
      } else if (_panelVisible) {
        setState(() => _panelIndex = (_panelIndex + 1) % store.channels.length);
        WidgetsBinding.instance.addPostFrameCallback((_) => _scrollPanelToSelection());
      } else {
        unawaited(_switchChannel(1));
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.select ||
        key == LogicalKeyboardKey.numpadEnter ||
        key == LogicalKeyboardKey.gameButtonA ||
        key == LogicalKeyboardKey.space) {
      if (_programPanelVisible) {
        _selectProgram();
      } else if (_panelVisible) {
        _selectPanelChannel();
      } else if (store.catchupFinished) {
        unawaited(store.returnToLive());
      } else if (store.error != null || player.state == TvPlaybackState.error) {
        if (!store.resolving) unawaited(store.retryCurrentStream());
      } else {
        _openPanel();
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape ||
        key == LogicalKeyboardKey.goBack ||
        key == LogicalKeyboardKey.browserBack ||
        key == LogicalKeyboardKey.backspace) {
      _handleBack();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowRight) {
      if (_panelVisible) {
        _openProgramPanel();
      } else if (!_programPanelVisible) {
        _openProgramPanel();
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowLeft && _programPanelVisible) {
      setState(() => _programPanelVisible = false);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.contextMenu || key == LogicalKeyboardKey.settings) {
      _openSettings();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _handleBack() {
    if (_backInFlight) return;
    final now = DateTime.now();
    final lastBack = _lastBackAt;
    if (lastBack != null && now.difference(lastBack) < const Duration(milliseconds: 250)) return;
    _lastBackAt = now;
    switch (TvBackPolicy.decide(
      programPanelVisible: _programPanelVisible,
      channelPanelVisible: _panelVisible,
      previousRouteAvailable: Navigator.of(context).canPop(),
    )) {
      case TvBackAction.closeProgramPanel:
        setState(() => _programPanelVisible = false);
        break;
      case TvBackAction.closeChannelPanel:
        setState(() => _panelVisible = false);
        break;
      case TvBackAction.popRoute:
        if (Navigator.of(context).canPop()) Navigator.of(context).pop();
        break;
      case TvBackAction.exitApplication:
        _backInFlight = true;
        unawaited(_exitCoordinator.exit().whenComplete(() {
          if (mounted) _backInFlight = false;
        }));
        break;
    }
  }

  Future<void> _switchChannel(int offset) async {
    if (store.channels.isEmpty) return;
    store.selectOffset(offset);
  }

  void _openSettings() {
    unawaited(Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => SettingsPage(store: store, player: player))).whenComplete(() {
      if (mounted) _focusNode.requestFocus();
    }));
  }

  void _showNotice(String message) {
    _noticeTimer?.cancel();
    if (!mounted) return;
    setState(() => _notice = message);
    _noticeTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _notice = null);
    });
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvoked: (didPop) {
        if (!didPop) _handleBack();
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Focus(
          autofocus: true,
          focusNode: _focusNode,
          onKey: _onRawKey,
          child: Stack(
            fit: StackFit.expand,
            children: [
              _buildPlayer(),
              _buildTopBar(),
              if (_showInfo) _buildInfoBar(),
              if (store.catchupFinished || store.error != null || player.state == TvPlaybackState.error)
                _buildError()
              else if (store.loading || (store.resolving && store.stream == null) ||
                  player.state == TvPlaybackState.loading || (player.buffering && player.videoStalled))
                _buildLoading(),
              ExcludeFocus(child: _buildChannelPanel()),
              ExcludeFocus(child: _buildProgramPanel()),
              if (_notice != null)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 34,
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
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPlayer() {
    return Center(
      child: AspectRatio(
        aspectRatio: player.aspectRatio ?? 16 / 9,
        child: Stack(
          fit: StackFit.expand,
          children: [
            FijkView(
              player: player.player,
              // The outer aspect ratio already uses the actual video size when known.
              fit: FijkFit.fill,
              color: Colors.black,
              fs: false,
              panelBuilder: (_, __, ___, ____, _____) => const SizedBox.shrink(),
            ),
            if (!player.rendered) const ColoredBox(color: Colors.black),
          ],
        ),
      ),
    );
  }

  Widget _buildTopBar() {
    final channel = store.current;
    return Positioned(
      top: 28,
      left: 36,
      right: 36,
      child: Row(
        children: [
          Image.asset('assets/images/ltv-logo.png', width: 54, height: 54),
          const SizedBox(width: 14),
          const Text('LegacyTV Live', style: TextStyle(color: Colors.white, fontSize: 25, fontWeight: FontWeight.w600)),
          const Spacer(),
          Text(channel == null ? '正在连接央视频' : '${channel.channelNumber.toString().padLeft(2, '0')}  ${channel.name}', style: const TextStyle(color: Colors.white70, fontSize: 22)),
        ],
      ),
    );
  }

  Widget _buildInfoBar() {
    final channel = store.current;
    if (channel == null) return const SizedBox.shrink();
    final currentProgram = store.currentProgram;
    final now = currentProgram?.title ?? (store.programs.isEmpty ? '节目单暂不可用' : store.programs.first.title);
    return Positioned(
      left: 36,
      bottom: 30,
      child: DecoratedBox(
        decoration: BoxDecoration(color: Colors.black.withOpacity(.72), borderRadius: BorderRadius.circular(12)),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 14),
          child: Row(children: [
            Text(channel.name, style: const TextStyle(color: Colors.white, fontSize: 26, fontWeight: FontWeight.w600)),
            const SizedBox(width: 22),
            Text(now, style: const TextStyle(color: Colors.white70, fontSize: 20)),
            if (player.state == TvPlaybackState.playing) ...[
              const SizedBox(width: 20),
              const Icon(Icons.circle, color: Colors.greenAccent, size: 12),
              const SizedBox(width: 8),
              Text(store.isCatchup ? '回看中' : '直播中', style: const TextStyle(color: Colors.greenAccent, fontSize: 18)),
            ],
            if (currentProgram?.start != null && currentProgram?.end != null) ...[
              const SizedBox(width: 18),
              SizedBox(width: 150, child: LinearProgressIndicator(value: _programProgress(currentProgram!), minHeight: 5, backgroundColor: Colors.white24, color: Colors.lightBlueAccent)),
            ],
          ]),
        ),
      ),
    );
  }

  Widget _buildLoading() {
    return Positioned.fill(
      child: IgnorePointer(
        child: Center(
          child: DecoratedBox(
            decoration: BoxDecoration(color: Colors.black.withOpacity(.62), borderRadius: BorderRadius.circular(14)),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 30, vertical: 22),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 3, color: Colors.white70)),
                const SizedBox(width: 16),
                Text(store.loading ? '正在加载频道' : player.rendered ? '正在缓冲' : store.isCatchup ? '正在连接回看' : '正在连接直播', style: const TextStyle(color: Colors.white, fontSize: 22)),
              ]),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildError() {
    return Positioned(
      left: 0,
      right: 0,
      bottom: 120,
      child: Center(
        child: Text(store.catchupFinished ? '回看已结束，按 OK 返回直播' : '${store.error ?? player.errorMessage}\n按 OK 重试', textAlign: TextAlign.center, style: const TextStyle(color: Colors.orangeAccent, fontSize: 20, height: 1.5)),
      ),
    );
  }

  double _programProgress(TvProgram program) {
    final start = program.start;
    final end = program.end;
    if (start == null || end == null || !end.isAfter(start)) return 0;
    final now = store.catchupPosition ?? DateTime.now();
    return ((now.difference(start).inMilliseconds / end.difference(start).inMilliseconds).clamp(0.0, 1.0)).toDouble();
  }

  /// 节目单允许 Provider 返回分组和子节目。播放器仍只接收一个
  /// TvProgram，但电视列表把层级展平成可滚动的行，避免 children 只停留
  /// 在缓存模型里而无法通过遥控器选择。
  List<_ProgramEntry> get _programEntries {
    final entries = <_ProgramEntry>[];
    void append(List<TvProgram> programs, int depth) {
      for (final program in programs) {
        entries.add(_ProgramEntry(program, depth));
        if (program.children.isNotEmpty) append(program.children, depth + 1);
      }
    }

    append(store.programs, 0);
    return entries;
  }

  List<_ChannelEntry> get _channelEntries {
    final entries = <_ChannelEntry>[];
    String? lastGroup;
    for (var index = 0; index < store.channels.length; index++) {
      final channel = store.channels[index];
      final group = channel.group.trim();
      if (group.isNotEmpty && group != lastGroup) {
        entries.add(_ChannelEntry.header(group));
        lastGroup = group;
      }
      entries.add(_ChannelEntry.channel(channel, index));
    }
    return entries;
  }

  Widget _buildChannelPanel() {
    final entries = _channelEntries;
    return AnimatedPositioned(
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
      left: _panelVisible ? 0 : -410,
      top: 0,
      bottom: 0,
      width: 410,
      child: Material(
        color: const Color(0xff111111).withOpacity(.96),
        child: SafeArea(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Padding(padding: EdgeInsets.fromLTRB(28, 26, 20, 20), child: Text('频道', style: TextStyle(color: Colors.white, fontSize: 30, fontWeight: FontWeight.w600))),
            Expanded(
              child: ListView.builder(
                controller: _panelScrollController,
                itemExtent: 62,
                itemCount: entries.length,
                itemBuilder: (context, index) {
                  final entry = entries[index];
                  if (entry.channel == null) {
                    return Padding(
                      padding: const EdgeInsets.only(left: 28, top: 18),
                      child: Text(entry.group!, style: const TextStyle(color: Colors.lightBlueAccent, fontSize: 16, fontWeight: FontWeight.w600)),
                    );
                  }
                  final channel = entry.channel!;
                  final selected = entry.channelIndex == _panelIndex;
                  final playing = channel.id == store.current?.id;
                  return AnimatedContainer(
                    duration: const Duration(milliseconds: 120),
                    margin: const EdgeInsets.symmetric(horizontal: 14, vertical: 3),
                    decoration: BoxDecoration(color: selected ? Colors.white : Colors.transparent, borderRadius: BorderRadius.circular(9)),
                    child: ListTile(
                      dense: true,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                      leading: Text(channel.channelNumber.toString().padLeft(2, '0'), style: TextStyle(color: selected ? Colors.black54 : Colors.white38, fontSize: 17)),
                      title: Text(channel.name, style: TextStyle(color: selected ? Colors.black : Colors.white, fontSize: 20, fontWeight: playing ? FontWeight.w600 : FontWeight.normal)),
                      trailing: playing ? Icon(Icons.play_arrow_rounded, color: selected ? Colors.black : Colors.lightBlueAccent) : null,
                      onTap: () {
                        setState(() => _panelIndex = entry.channelIndex!);
                        _selectPanelChannel();
                      },
                    ),
                  );
                },
              ),
            ),
            const Padding(padding: EdgeInsets.fromLTRB(28, 12, 20, 24), child: Text('上下换台 · OK 确认 · 返回关闭', style: TextStyle(color: Colors.white38, fontSize: 16))),
          ]),
        ),
      ),
    );
  }

  Widget _buildProgramPanel() {
    final entries = _programEntries;
    return AnimatedPositioned(
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
      right: _programPanelVisible ? 0 : -500,
      top: 0,
      bottom: 0,
      width: 500,
      child: Material(
        color: const Color(0xff111111).withOpacity(.96),
        child: SafeArea(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(28, 26, 20, 12),
              child: Row(children: [
                const Text('节目单', style: TextStyle(color: Colors.white, fontSize: 30, fontWeight: FontWeight.w600)),
                const Spacer(),
                if (store.isCatchup)
                  TextButton(onPressed: () { setState(() => _programPanelVisible = false); unawaited(store.returnToLive()); }, child: const Text('返回直播')),
              ]),
            ),
            Expanded(
              child: ListView.builder(
                controller: _programScrollController,
                itemExtent: 64,
                itemCount: entries.length,
                itemBuilder: (context, index) {
                  final entry = entries[index];
                  final program = entry.program;
                  final selected = index == _programIndex;
                  final playing = program == store.currentProgram;
                  final time = program.start == null ? '--:--' : '${program.start!.hour.toString().padLeft(2, '0')}:${program.start!.minute.toString().padLeft(2, '0')}';
                  return AnimatedContainer(
                    duration: const Duration(milliseconds: 120),
                    margin: const EdgeInsets.symmetric(horizontal: 14, vertical: 3),
                    decoration: BoxDecoration(color: selected ? Colors.white : Colors.transparent, borderRadius: BorderRadius.circular(9)),
                    child: ListTile(
                      dense: true,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 16),
                      leading: Text(time, style: TextStyle(color: selected ? Colors.black54 : Colors.white38, fontSize: 17)),
                      title: Padding(
                        padding: EdgeInsets.only(left: entry.depth * 20.0),
                        child: Text(program.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: selected ? Colors.black : Colors.white, fontSize: 19, fontWeight: playing ? FontWeight.w600 : FontWeight.normal)),
                      ),
                      trailing: playing ? Icon(Icons.play_arrow_rounded, color: selected ? Colors.black : Colors.lightBlueAccent) : null,
                      onTap: () { setState(() => _programIndex = index); _selectProgram(); },
                    ),
                  );
                },
              ),
            ),
            const Padding(padding: EdgeInsets.fromLTRB(28, 12, 20, 24), child: Text('上下选择 · OK 回看 · 返回关闭', style: TextStyle(color: Colors.white38, fontSize: 16))),
          ]),
        ),
      ),
    );
  }
}

class _ProgramEntry {
  final TvProgram program;
  final int depth;

  const _ProgramEntry(this.program, this.depth);
}

class _ChannelEntry {
  final String? group;
  final TvChannel? channel;
  final int? channelIndex;

  const _ChannelEntry.header(this.group)
      : channel = null,
        channelIndex = null;

  const _ChannelEntry.channel(this.channel, this.channelIndex) : group = null;
}
