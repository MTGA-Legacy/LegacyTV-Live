enum TvBackAction { closeProgramPanel, closeChannelPanel, popRoute, exitApplication }

class TvBackPolicy {
  static TvBackAction decide({required bool programPanelVisible, required bool channelPanelVisible, bool previousRouteAvailable = false}) {
    if (programPanelVisible) return TvBackAction.closeProgramPanel;
    if (channelPanelVisible) return TvBackAction.closeChannelPanel;
    if (previousRouteAvailable) return TvBackAction.popRoute;
    return TvBackAction.exitApplication;
  }
}
