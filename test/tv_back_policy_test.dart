import 'package:flutter_test/flutter_test.dart';
import 'package:legacytv_live/core/navigation/tv_back_policy.dart';
import 'package:legacytv_live/core/navigation/tv_exit_coordinator.dart';

void main() {
  test('Back first closes the deepest visible panel', () {
    expect(
      TvBackPolicy.decide(programPanelVisible: true, channelPanelVisible: true),
      TvBackAction.closeProgramPanel,
    );
    expect(
      TvBackPolicy.decide(programPanelVisible: false, channelPanelVisible: true),
      TvBackAction.closeChannelPanel,
    );
    expect(
      TvBackPolicy.decide(programPanelVisible: false, channelPanelVisible: false),
      TvBackAction.exitApplication,
    );
    expect(
      TvBackPolicy.decide(programPanelVisible: false, channelPanelVisible: false, previousRouteAvailable: true),
      TvBackAction.popRoute,
    );
  });

  test('application exit stops refresh and player before leaving, only once', () async {
    final steps = <String>[];
    final exit = TvExitCoordinator(
      stopRefreshing: () async => steps.add('refresh'),
      stopPlayer: () async => steps.add('player'),
      exitPlatform: () async => steps.add('platform'),
    );

    await Future.wait([exit.exit(), exit.exit()]);

    expect(steps, ['refresh', 'player', 'platform']);
  });
}
