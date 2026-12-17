import QtQuick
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
  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.engine?.info?.muted ? "󰖁" : "󰓃"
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
        onDismiss: root.close()
      }
    }
  }
}
