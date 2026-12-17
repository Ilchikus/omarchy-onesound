// The demo captions and simulated music belong to the README only.
// Load the shipped controls and window renderer with fictional, offline data.
import QtQuick
import Quickshell
import qs.Commons
import qs.Commons as Commons
import "plugin" as OneSound

ShellRoot {
  id: demo
  property int frame: 0
  readonly property real phase: frame / 15
  readonly property bool recording: frame >= 24 && frame < 80
  readonly property bool transcribed: frame >= 82 && frame < 144
  readonly property bool group: frame >= 102 && frame < 139
  readonly property real duck: smooth((frame - 24) / 4) - smooth((frame - 80) / 4)
  readonly property int volume: 6400 - Math.round(2200 * (smooth((frame - 105) / 9) - smooth((frame - 124) / 10)))
  readonly property real shownLevel: .57 + .24 * Math.sin(phase * 6) + .17 * Math.sin(phase * 11)
  readonly property bool preview: false
  readonly property var target: ({found:true, x:1, y:1, w:editor.width - 2, h:editor.height - 2})
  readonly property color borderColor: "#71dec5"
  readonly property color voice: "#ff967e"
  readonly property real rounding: 13
  readonly property real roundingPower: 2
  readonly property real step: 7
  readonly property real calm: 3
  readonly property real reach: 16
  readonly property real edgeOpacity: .74

  function smooth(t) {
    t = Math.max(0, Math.min(1, t))
    return t * t * (3 - 2 * t)
  }
  function beat(i, f) {
    var t = f * 2 * Math.PI / 150
    return (.23 + .41 * Math.pow(.5 + .5 * Math.sin(t * 15 - i * .63), 2)
                + .23 * (.5 + .5 * Math.cos(t * 23 + i * 1.37))
                + .13 * Math.sin(i * 2.4 + t * 7)) * Math.sqrt(demo.volume / 6400)
  }
  readonly property var samples: {
    var bars = []
    for (var i = 0; i < 10; ++i) bars.push(beat(i, frame))
    return bars
  }
  QtObject {
    id: example
    property var info: ({
      settings: {glow:true, intensity:80, sensitivity:100, muffle:true, level:60, cutoff:700, fade:250,
                 color:"theme", discover:true, syncVolume:true, syncTalk:false},
      devices:["c9e6008a3c7b","93b734cf4357"], device:"85e7a285f165", mixer:true,
      volume:demo.volume, muted:false, talking:demo.recording, wet:demo.recording, paired:true, online:true
    })
  }
  component Txt: Text {
    textFormat: Text.PlainText
    color: "#e5edf6"
    font.family: "DejaVu Sans"
    font.pixelSize: 16
  }
  component Icon: Txt {
    font.family: "CaskaydiaMono Nerd Font"
    horizontalAlignment: Text.AlignHCenter
    verticalAlignment: Text.AlignVCenter
  }
  FloatingWindow {
    implicitWidth: 1080; implicitHeight: 664
    Rectangle {
      id: host
      anchors.fill: parent
      gradient: Gradient { GradientStop { position:0; color:"#162331" } GradientStop { position:1; color:"#0d141e" } }
      Item {
        x:50; y:53; width:488; height:558
        Row {
          spacing: 17
          Row {
            spacing:4; height:56
            Repeater {
              model:[15,30,44,23,35,16]
              Rectangle { required property int modelData; width:5; height:modelData; anchors.verticalCenter:parent.verticalCenter; radius:3; color:demo.borderColor }
            }
          }
          Txt { text:"OneSound"; font.bold:true; font.letterSpacing:-1.6; font.pixelSize:44; height:56; verticalAlignment:Text.AlignVCenter }
        }
        Txt { y:69; text:"Audio sync for OpenWhispr"; font.pixelSize:22; color:"#b3c4d6" }
        Rectangle {
          id: editor
          y:132; width:parent.width; height:235; radius:14; color:"#101822"
          border.color:demo.recording ? demo.borderColor : "#3c4b60"; border.width:1
          Txt { x:31; y:24; text:"notes.md"; font.family:"monospace"; font.pixelSize:15; color:"#94a7bf" }
          Row {
            anchors.right:parent.right; anchors.rightMargin:30; y:30; spacing:6
            Repeater { model:3; Rectangle { width:7; height:7; radius:4; color:"#48586c" } }
          }
          Rectangle { x:31; y:58; width:parent.width - 62; height:1; color:"#293a4c" }
          Txt { x:31; y:81; text:"Field notes"; font.bold:true; font.pixelSize:23 }
          Txt { x:31; y:126; text:"The tide was out by sunrise."; color:"#c4d4e4"; font.pixelSize:19 }
          Txt { id: words; x:31; y:159; text:demo.transcribed ? "We could hear the gulls." : ""; color:"#c4d4e4"; font.pixelSize:19 }
          Rectangle { x:words.x + words.implicitWidth + 2; y:161; width:2; height:21; color:demo.borderColor; visible:demo.frame % 15 < 9 }
          OneSound.WindowGlow { id: glow; effect:demo; animate:false }
        }
        // Explanatory graphics live below the example window, outside OneSound.
        Item {
          y:392; width:parent.width; height:78
          Icon {
            width:42; height:parent.height
            font.pixelSize:35; text:"󰝚"; color:demo.borderColor
          }
          Row {
            x:61; height:parent.height; spacing:4
            Repeater {
              model:31
              Rectangle {
                required property int index
                width:5; radius:3; anchors.verticalCenter:parent.verticalCenter
                height:Math.max(4, Math.round(72 * demo.beat(index, demo.frame) * (1 - .80 * demo.duck)))
                color:Qt.alpha(demo.borderColor, 1 - .28 * demo.duck)
              }
            }
          }
          Txt {
            anchors.right:parent.right; anchors.rightMargin:3; anchors.verticalCenter:parent.verticalCenter
            text:demo.recording ? "Muffled" : "Playing"
            font.pixelSize:20; font.bold:true; color:demo.recording ? "#b3c4d6" : demo.borderColor
          }
        }
        Rectangle { y:488; width:parent.width; height:1; color:"#293a4c" }
        Row {
          y:516; height:40; spacing:13
          Rectangle {
            width:73; height:30; radius:6; anchors.verticalCenter:parent.verticalCenter
            color:"#202f40"; border.color:"#41536b"
            Txt { anchors.centerIn:parent; text:"DEMO"; font.bold:true; font.letterSpacing:1.6; font.pixelSize:13; color:"#b7c8dc" }
          }
          Icon {
            height:parent.height; width:29; font.pixelSize:26
            text:demo.group ? "󰕾" : "󰍬"
            color:demo.recording ? demo.voice : "#9bafc7"
          }
          Txt {
            anchors.verticalCenter:parent.verticalCenter
            text:demo.recording ? "Yapping started" : demo.group ? "Volume synced" : demo.transcribed ? "Dictation ended" : "Before dictation"
            color:demo.recording ? demo.voice : "#ced9e6"
            font.pixelSize:22; font.bold:true
          }
          Row {
            visible:demo.recording; height:parent.height; spacing:4
            Repeater {
              model:8
              Rectangle {
                required property int index
                anchors.verticalCenter:parent.verticalCenter
                width:4; radius:2; color:demo.voice
                height:4 + 30 * demo.shownLevel * (.6 + .4 * Math.sin(index * 2.4 + demo.phase * 9))
              }
            }
          }
        }
      }
      Rectangle {
        width:451; height:Math.max(526, panel.implicitHeight + 44)
        x:579; anchors.verticalCenter:parent.verticalCenter; radius:16
        color:Commons.Color.popups.background; border.width:1; border.color:"#35495e"
        OneSound.OneSoundPanel {
          id: panel
          x:23; y:21; width:405
          engine:example; playback:demo.samples; devicesTab:demo.group
        }
      }
    }
  }
  Timer {
    id: draw
    interval: 82
    onTriggered: host.grabToImage(function(result) {
      var path = Quickshell.env("ONESOUND_FRAMES") + "/" + String(demo.frame).padStart(3,"0") + ".png"
      if (!result.saveToFile(path)) { console.error("Frame save failed"); Qt.quit(); return }
      if (++demo.frame >= 150) { Qt.quit(); return }
      glow.rebuild()
      draw.restart()
    })
  }
  Timer {
    interval: 650; running:true
    onTriggered: {
      Commons.Color.shellValues = ({})
      Commons.Color.accent = demo.borderColor
      Commons.Color.foreground = "#e5edf6"
      Commons.Color.background = "#1a2737"
      Style.fontBaseSize = 14
      Style.reduceMotion = false
      glow.rebuild()
      draw.start()
    }
  }
}
