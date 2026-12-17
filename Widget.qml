import QtQuick
import Quickshell.Services.Pipewire
import qs.Commons as Commons
import qs.Commons
import qs.Ui

BarWidget {
  id: root
  moduleName: "io.github.ilchikus.onesound"
  readonly property var engine: bar?.shell?.serviceFor(moduleName) ?? null
  property bool popupOpen: false
  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight
  function close() { popupOpen = false }
  Commons.Translations { id: tr; directory: Qt.resolvedUrl("i18n") }
  // Sample the input to the smart filter only while the controls are open.
  // The panel applies its wet gain to this short history, never to the slider.
  readonly property bool metering: popupOpen && !Style.reduceMotion && !!engine?.info?.mixer
                                  && engine.info.volume > 0 && !engine.info.muted
  readonly property var playbackNode: metering
    ? (Pipewire.nodes?.values.find(n => n?.isSink && n.name === "onesound_filter") ?? Pipewire.defaultAudioSink) : null
  property var peaks: []
  onPlaybackNodeChanged: peaks = []
  PwObjectTracker { objects: root.playbackNode ? [root.playbackNode] : [] }
  PwNodePeakMonitor {
    id: peak
    node: root.playbackNode
    enabled: !!root.playbackNode
  }
  Timer {
    interval: 80
    repeat: true
    running: !!root.playbackNode && (peak.peak > 0 || root.peaks.some(v => v > 0))
    onTriggered: root.peaks = root.peaks.slice(-9).concat([Math.min(1, peak.peak)])
  }

  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.engine?.info?.muted ? "󰖁" : root.engine?.info?.talking ? "󰍬"
          : root.engine?.info?.wet ? "󰕿" : "󰓃"
    tooltipText: tr.t("tooltip")
    active: root.engine?.info?.talking ?? false
    onPressed: function(mouseButton) {
      if (mouseButton === Qt.RightButton && root.engine)
        root.engine.send({action: "mute", value: root.engine.info.muted ? 0 : 1})
      else root.popupOpen = !root.popupOpen
    }
    onWheelMoved: delta => {
      if (root.engine) root.engine.send({action: "volume", value: Math.max(0, Math.min(10000,
        (root.engine.info.volume || 0) + (delta > 0 ? 250 : -250)))})
    }
  }
  PopupCard {
    id: popup
    anchorItem: root
    owner: root
    bar: root.bar
    open: root.popupOpen
    contentWidth: popup.fittedContentWidth(Style.space(405) + popup.padding * 2 + Style.space(4))
    contentHeight: popup.fittedContentHeight(panel.implicitHeight)
    Flickable {
      anchors.fill: parent
      id: scroller
      clip: true
      contentWidth: width
      contentHeight: panel.implicitHeight
      boundsBehavior: Flickable.StopAtBounds
      OneSoundPanel {
        id: panel
        width: scroller.width
        engine: root.engine
        playback: root.peaks
        onDismiss: root.close()
      }
    }
  }
}
