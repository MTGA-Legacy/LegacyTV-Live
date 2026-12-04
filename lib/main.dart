import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'core/debug/debug_server.dart';
import 'core/log/logger.dart';
import 'core/network/http_client.dart';
import 'core/player/tv_player_controller.dart';
import 'core/settings/preferences.dart';
import 'core/tv/tv_store.dart';
import 'core/tv/yangshipin_provider.dart';
import 'pages/tv_page.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await SystemChrome.setPreferredOrientations([DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]);
  await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  LoggerStore.init();
  HttpOverrides.global = LegacyTlsOverrides();
  await TvPreferences.init();

  final store = TvStore(provider: YangshipinProvider());
  final player = TvPlayerController();
  await player.initialize();
  final debug = DebugServer(store: store, player: player);
  unawaited(debug.start());

  runApp(LegacyTvApp(store: store, player: player));
}

class LegacyTvApp extends StatefulWidget {
  final TvStore store;
  final TvPlayerController player;
  const LegacyTvApp({super.key, required this.store, required this.player});

  @override
  State<LegacyTvApp> createState() => _LegacyTvAppState();
}

class _LegacyTvAppState extends State<LegacyTvApp> {
  @override
  void dispose() {
    unawaited(widget.player.disposePlayer());
    widget.store.dispose();
    super.dispose();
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
