class TvExitCoordinator {
  final Future<void> Function() stopRefreshing;
  final Future<void> Function() stopPlayer;
  final Future<void> Function() exitPlatform;

  Future<void>? _exit;

  TvExitCoordinator({required this.stopRefreshing, required this.stopPlayer, required this.exitPlatform});

  Future<void> exit() => _exit ??= _run();

  Future<void> _run() async {
    try {
      await stopRefreshing();
    } finally {
      try {
        await stopPlayer();
      } finally {
        await exitPlatform();
      }
    }
  }
}
