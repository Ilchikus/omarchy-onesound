import QtQuick
import qs.Commons
import qs.Commons as Commons
import qs.Ui

Column {
  id: panel
  required property var engine
  property bool devicesTab: false
  property bool confirming: false
  signal dismiss()
  readonly property var info: engine?.info || ({})
  readonly property var prefs: info.settings || ({})
  readonly property color ink: Commons.Color.popups.text
  readonly property color accent: Commons.Color.accent
  readonly property color faint: Qt.alpha(ink, .68)
  readonly property int count: (info.devices || []).length
  spacing: Style.space(9)
  Commons.Translations { id: tr; directory: Qt.resolvedUrl("i18n") }
  function cmd(action) { if (engine) engine.send({action: action}) }
  function change(key, value) { if (engine) engine.send({action:"set", name:key, value:value}) }
  Timer { id: forget; interval: 4000; onTriggered: panel.confirming = false }

  component Label: Text {
    textFormat: Text.PlainText
    color: panel.ink
    font.family: Style.font.family
    font.pixelSize: Style.font.body
    verticalAlignment: Text.AlignVCenter
    elide: Text.ElideRight
  }
  component Note: Label {
    width: parent.width
    wrapMode: Text.WordWrap
    elide: Text.ElideNone
    color: panel.faint
    font.pixelSize: Style.font.caption
  }
  component Line: Rectangle {
    width: parent.width; height: 1; color: Qt.alpha(panel.ink, .15)
  }
  component Choice: Button {
    height: Style.space(35)
    fontSize: Style.font.body
    horizontalPadding: Style.space(8)
    foreground: panel.ink
    accent: panel.accent
    bordered: true
    focusable: true
  }
  component Option: Item {
    id: opt
    required property string field
    width: parent.width
    height: Style.space(30)
    Label {
      anchors.left: parent.left; anchors.right: toggle.left
      anchors.verticalCenter: parent.verticalCenter
      font.bold: true
      text: tr.t(opt.field)
    }
    ToggleSwitch {
      id: toggle
      anchors.right: parent.right; anchors.rightMargin: -cursorPad
      anchors.verticalCenter: parent.verticalCenter
      checked: !!panel.prefs[opt.field]
      onToggled: panel.change(opt.field, !checked)
    }
  }
  component Setting: Row {
    id: setting
    required property string field
    property int low: 0
    property int high: 100
    property int increment: 1
    property string unit: "%"
    width: parent.width
    spacing: Style.space(5)
    Label { width: setting.width * .42; height: range.height; text: tr.t(setting.field) }
    PanelSlider {
      id: range
      minimum: setting.low; maximum: setting.high; integer: true; step: setting.increment
      value: panel.prefs[setting.field] ?? setting.low
      width: setting.width * .58 - setting.spacing * 2 - reading.width
      fillColor: panel.accent; knobColor: panel.ink; trackColor: Qt.alpha(panel.ink, .17)
      onReleased: v => panel.change(setting.field, Math.round(v / setting.increment) * setting.increment)
    }
    Label {
      id: reading; width: Style.space(82); height: range.height; horizontalAlignment: Text.AlignRight
      color: panel.faint
      text: Commons.I18n.formatNumber(Math.round(range.liveValue)) + setting.unit
    }
  }

  Item {
    width: parent.width; height: Style.space(32)
    Label {
      anchors.left: parent.left; anchors.verticalCenter: parent.verticalCenter
      text: "OneSound"; font.bold: true; font.pixelSize: Style.font.subtitle
    }
    Label {
      anchors.right: parent.right; anchors.verticalCenter: parent.verticalCenter
      text: panel.info.talking ? tr.t("recording") : panel.info.online
            ? tr.t("online").arg(Commons.I18n.formatNumber(panel.count + 1)) : tr.t("local")
      color: panel.info.online || panel.info.talking ? panel.accent : panel.faint
    }
  }
  Row {
    width: parent.width; spacing: Style.space(10)
    Choice {
      id: muteButton
      width: Style.space(47); text: panel.info.muted ? "󰖁" : "󰕾"
      selected: panel.info.muted ?? false
      tooltipText: tr.t(panel.info.muted ? "unmute" : "mute")
      enabled: !!panel.info.mixer
      onClicked: panel.engine.send({action: "mute", value: panel.info.muted ? 0 : 1})
    }
    PanelSlider {
      id: master
      anchors.verticalCenter: muteButton.verticalCenter
      minimum: 0; maximum: 10000; step: 25; integer: true
      value: panel.info.volume || 0
      enabled: !!panel.info.mixer
      width: parent.width - muteButton.width - volumeLabel.width - parent.spacing * 2
      fillColor: panel.info.muted ? panel.faint : panel.accent
      trackColor: Qt.alpha(panel.ink,.17); knobColor: panel.ink
      onMoved: v => panel.engine.send({action:"volume", value:Math.round(v)})
      onRightClicked: muteButton.clicked()
    }
    Label {
      id: volumeLabel; width: Style.space(55); height: muteButton.height
      text: Commons.I18n.formatNumber(Math.round(master.liveValue / 100)) + "%"
      font.bold: true; horizontalAlignment: Text.AlignRight
    }
  }
  Row {
    width: parent.width; spacing: Style.space(6)
    Choice { width: (parent.width - parent.spacing) / 2; text: tr.t("effects"); selected: !panel.devicesTab; onClicked: panel.devicesTab = false }
    Choice { width: (parent.width - parent.spacing) / 2; text: tr.t("devices"); selected: panel.devicesTab; onClicked: panel.devicesTab = true }
  }
  Note { visible: !!panel.info.issue; text: panel.info.issue ? tr.t(panel.info.issue) : ""; color: Commons.Color.warning }
  Column {
    width: parent.width; spacing: panel.spacing; visible: !panel.devicesTab
    Option { field: "glow" }
    Column {
      width: parent.width; spacing: panel.spacing; visible: !!panel.prefs.glow
      Setting { field: "intensity"; low: 10 }
      Setting { field: "sensitivity"; low: 25; high: 200; increment: 5 }
      Row {
        width: parent.width; spacing: Style.space(9)
        Label { height: palette.height; width: parent.width - palette.width - parent.spacing; text: tr.t("color") }
        Row {
          id: palette; spacing: Style.space(9)
          Choice { text: tr.t("theme"); selected: panel.prefs.color === "theme"; onClicked: panel.change("color", "theme") }
          Repeater {
            model: ["#79BFFF","#62DAB5","#C8A4FF","#FFAB71"]
            Rectangle {
              required property string modelData
              width: Style.space(24); height: width; radius: width/2
              anchors.verticalCenter: parent.verticalCenter
              border.width: panel.prefs.color === modelData ? 2 : 0
              border.color: panel.ink; color: modelData
              MouseArea { anchors.fill: parent; cursorShape: Qt.PointingHandCursor; onClicked: panel.change("color", parent.modelData) }
            }
          }
        }
      }
    }
    Line {}
    Option { field: "muffle" }
    Column {
      width: parent.width; spacing: panel.spacing; visible: !!panel.prefs.muffle
      Setting { field: "level" }
      Setting { field: "cutoff"; low: 150; high: 5000; increment: 50; unit: " Hz" }
      Setting { field: "fade"; high: 1000; increment: 25; unit: " ms" }
    }
    Choice {
      width: parent.width; text: tr.t("preview"); enabled: !!panel.prefs.glow || !!panel.prefs.muffle
      onClicked: { panel.cmd("preview"); panel.dismiss() }
    }
  }
  Column {
    width: parent.width; spacing: panel.spacing; visible: panel.devicesTab
    Label { text: tr.t("group"); font.bold: true }
    Note { text: tr.t("groupInfo"); visible: !panel.info.paired }
    Note { text: tr.t("pairing"); visible: !panel.info.paired }
    Row {
      width: parent.width; spacing: Style.space(6); visible: !panel.info.paired
      Choice { width: (parent.width - parent.spacing)*.42; text: tr.t("create"); onClicked: panel.cmd("create") }
      Choice { width: (parent.width - parent.spacing)*.58; text: tr.t("join"); onClicked: panel.cmd("join") }
    }
    Note { text: tr.t("private"); visible: !panel.info.paired }
    Column {
      width: parent.width; spacing: panel.spacing; visible: !!panel.info.paired
      Option { field: "syncVolume" }
      Option { field: "syncTalk" }
      Option { field: "discover" }
      Note { visible: !panel.prefs.discover; text: tr.t("autodiscovery") }
      Line {}
      Note {
        text: tr.t("local") + "  ·  " + (panel.info.device || "")
      }
      Note {
        visible: !panel.count
        text: tr.t(panel.info.online ? "waiting" : "pause")
      }
      Repeater {
        model: panel.info.devices || []
        Note { required property string modelData; text: tr.t("device") + "  ·  " + modelData; color: panel.accent }
      }
      Row {
        width: parent.width; spacing: Style.space(6)
        Choice { width: (parent.width - parent.spacing)*.5; text: tr.t("copy"); onClicked: panel.cmd("copy") }
        Choice { width: (parent.width - parent.spacing)*.5; text: tr.t("probe"); enabled: !!panel.info.online; onClicked: panel.cmd("probe") }
      }
      Choice {
        width: parent.width; text: tr.t(panel.confirming ? "confirm" : "leave")
        onClicked: {
          if (panel.confirming) { panel.cmd("leave"); panel.confirming = false }
          else { panel.confirming = true; forget.restart() }
        }
      }
    }
    Note {
      visible: !!panel.info.notice
      text: !panel.info.notice ? "" : panel.info.notice === "probed"
            ? tr.t("probed").arg(Commons.I18n.formatNumber(panel.info.replies || 0)) : tr.t(panel.info.notice)
    }
  }
}
