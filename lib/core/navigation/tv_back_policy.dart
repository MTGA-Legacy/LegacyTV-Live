enum TvBackAction { closeProgramPanel, closeChannelPanel, exitApplication }

class TvBackPolicy {
  static TvBackAction decide({required bool programPanelVisible, required bool channelPanelVisible}) {
    if (programPanelVisible) return TvBackAction.closeProgramPanel;
    if (channelPanelVisible) return TvBackAction.closeChannelPanel;
    return TvBackAction.exitApplication;
  }
}
