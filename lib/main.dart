import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'core/debug/debug_server.dart';
import 'core/log/logger.dart';
import 'core/network/http_client.dart';
import 'core/network/local_hls_proxy.dart';
import 'core/player/tv_player_controller.dart';
import 'core/settings/preferences.dart';
import 'core/tv/tv_store.dart';
import 'core/tv/models.dart';
import 'core/tv/yangshipin_provider.dart';
import 'pages/tv_page.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await SystemChrome.setPreferredOrientations([DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]);
  await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  LoggerStore.init();
  HttpOverrides.global = LegacyTlsOverrides();
  await TvPreferences.init();

  final provider = YangshipinProvider();
  final registry = TvProviderRegistry([provider]);
  final selectedProvider = registry[TvPreferences.providerId] ?? provider;
  final store = TvStore(provider: selectedProvider, registry: registry);
  final hlsProxy = LocalHlsProxy(store: store);
  await hlsProxy.start();
  final player = TvPlayerController(hlsProxy: hlsProxy, refreshStream: store.retryCurrentStream);
  player.autoRetry = TvPreferences.autoRetry;
  final debug = DebugServer(store: store, player: player);
  // 先启动局域网接口，再初始化原生播放器；即使 IJK 初始化较慢或失败，
  // 也能通过 10381 读取启动阶段的错误和网络状态。
  unawaited(debug.start());
  await player.initialize();

  runApp(LegacyTvApp(store: store, player: player, hlsProxy: hlsProxy, debug: debug));
}

class LegacyTvApp extends StatefulWidget {
  final TvStore store;
  final TvPlayerController player;
  final LocalHlsProxy hlsProxy;
  final DebugServer debug;
  const LegacyTvApp({super.key, required this.store, required this.player, required this.hlsProxy, required this.debug});

  @override
  State<LegacyTvApp> createState() => _LegacyTvAppState();
}

class _LegacyTvAppState extends State<LegacyTvApp> with WidgetsBindingObserver {
  bool _backgrounded = false;
  Future<void>? _disposeFuture;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.detached) {
      widget.store.pauseBackgroundRefresh();
      // 系统回收应用时也走完整释放流程，避免本地 HLS 代理和 Provider
      // 连接池跨越下一次启动继续占用资源。
      unawaited(_disposeFuture ??= _disposeResources());
      return;
    }
    if (state == AppLifecycleState.inactive || state == AppLifecycleState.paused) {
      if (_backgrounded) return;
      _backgrounded = true;
      widget.store.pauseBackgroundRefresh();
      unawaited(widget.player.pauseForBackground());
    } else if (state == AppLifecycleState.resumed) {
      if (!_backgrounded) return;
      _backgrounded = false;
      unawaited(_resumeFromBackground());
    }
  }

  Future<void> _resumeFromBackground() async {
    // 先让播放器退出后台状态，再允许 Store 重新解析地址，避免刷新回调
    // 在播放器仍被挂起时被丢弃。
    await widget.player.resumeFromBackground();
    if (mounted && !_backgrounded && !widget.player.backgroundPaused) widget.store.resumeBackgroundRefresh();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.store.pauseBackgroundRefresh();
    unawaited(_disposeFuture ??= _disposeResources());
    super.dispose();
  }

  Future<void> _disposeResources() async {
    await widget.player.disposePlayer();
    await widget.debug.close();
    await widget.hlsProxy.close();
    await widget.store.close();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'LegacyTV Live',
      theme: ThemeData.dark(useMaterial3: false).copyWith(
        scaffoldBackgroundColor: Colors.black,
        textTheme: ThemeData.dark().textTheme.apply(fontFamily: 'sans'),
      ),
      home: TvPage(tvStore: widget.store, player: widget.player),
    );
  }
}
