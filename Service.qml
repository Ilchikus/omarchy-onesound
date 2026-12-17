import QtQuick
import Quickshell
import Quickshell.Hyprland
import Quickshell.Io
import Quickshell.Services.Pipewire
import Quickshell.Wayland
import qs.Commons
import qs.Commons as Commons
import qs.Ui

// While OpenWhispr records, a soft wave of the window border's colour rises
// inward from the border of the active window, fading to transparent. Its
// depth follows the microphone OpenWhispr records from.
//
// The helper combines the PipeWire stream and D-Bus recording state.
// Remote speech lowers playback without lighting the local window.
Item {
  id: root

  // Injected by omarchy-shell (the service loader).
  property var shell: null

  property var info: ({})
  readonly property var prefs: info.settings || ({})
  property bool preview: false
  property bool starting: true
  property int retries: 0

  function send(message) {
    if (helper.running) helper.write(JSON.stringify(message) + "\n")
    if (message.action === "preview") { preview = true; endPreview.restart() }
  }
  Timer { id: endPreview; interval: 2500; onTriggered: root.preview = false }
  Process {
    id: helper
    command: ["python3", "-I", "-B", decodeURIComponent(Qt.resolvedUrl("onesound.py").toString().replace(/^file:\/\//, "")), "--plugin"]
    stdinEnabled: true
    running: true
    stdout: SplitParser {
      onRead: function(line) {
        try {
          var msg = JSON.parse(line)
          if (msg.settings && Array.isArray(msg.devices)) {
            root.info = msg
            root.starting = false
            root.retries = 0
          }
        } catch (e) { console.warn("OneSound: invalid helper message") }
      }
    }
    onExited: {
      root.info = {issue: "offline"}
      if (++root.retries <= 4) restart.restart()
    }
  }
  Timer { id: restart; interval: 1600; onTriggered: helper.running = true }
  Component.onDestruction: { if (helper.running) helper.write('{"action":"quit"}\n') }

  // The program behind OpenWhispr's audio streams.
  readonly property string recorderBinary: "open-whispr-app"

  // ---- Look (logical pixels / 0..1) -------------------------------------------
  readonly property real calm: 3           // depth of the glow in silence
  readonly property real reach: 16         // extra depth at full voice
  readonly property real edgeOpacity: (prefs.intensity || 65) / 110 // opacity right at the border; fades to 0 inward
  readonly property real step: 8           // distance between points along the wave

  // ---- Recording and level ------------------------------------------------------
  readonly property var streamNodes: {
    if (!Pipewire.nodes) return []
    var nodes = Pipewire.nodes.values
    var streams = []
    for (var i = 0; i < nodes.length; i++) {
      if (nodes[i] && nodes[i].isStream && !nodes[i].isSink) streams.push(nodes[i])
    }
    return streams
  }

  // The microphone linked into OpenWhispr's capture stream, or null when it
  // isn't recording.
  readonly property var recordedMicrophone: {
    if (!Pipewire.linkGroups) return null
    var groups = Pipewire.linkGroups.values
    for (var i = 0; i < groups.length; i++) {
      var source = groups[i].source
      var stream = groups[i].target
      if (!source || !stream || !isRecorder(stream)) continue
      if (source.isSink || source.isStream || !source.audio) continue
      return source
    }
    return null
  }

  readonly property bool recording: prefs.glow !== false && (preview || !!info.talking)

  // Peak-follower (0..1) and the smoothed value the drawing uses.
  property real level: 0
  property real shownLevel: 0
  property real phase: 0

  // The active border colour, read from Hyprland when recording starts.
  property color themeBorder: Commons.Color.accent
  readonly property color borderColor: prefs.color && prefs.color !== "theme" ? prefs.color : themeBorder
  property int borderSize: 2
  property real rounding: 6
  property real roundingPower: 2

  function isRecorder(node) {
    var binary = node.properties ? node.properties["application.process.binary"] : ""
    return binary === root.recorderBinary
  }

  // Quickshell reports the peak on PipeWire's cubic volume scale, so 60 * log10
  // of it is dBFS. A quiet room sits below -45 dBFS and close speech near -15.
  function followPeak(peak) {
    var next = peak > 0 ? Math.max(0, Math.min(1, (60 * Math.log(peak) / Math.LN10 + 45) / 30)) : 0
    next = Math.min(1, next * (prefs.sensitivity || 100) / 100)
    level = next > level ? next : level + (next - level) * 0.18
  }

  function refreshWindows() {
    Hyprland.refreshMonitors()
    Hyprland.refreshToplevels()
  }

  onRecordingChanged: {
    if (recording) {
      refreshWindows()
      borderProc.running = true
    } else {
      level = 0
      shownLevel = 0
    }
  }

  PwObjectTracker { objects: root.streamNodes }

  PwNodePeakMonitor {
    node: root.recordedMicrophone
    enabled: root.recording
    onPeakChanged: root.followPeak(peak)
  }

  // "gradient": "ff7fbbb3 0deg" -> the first colour, AARRGGBB.
  Process {
    id: borderProc
    command: ["sh", "-c", "hyprctl getoption general:col.active_border -j; hyprctl getoption general:border_size -j; echo; hyprctl getoption decoration:rounding -j; echo; hyprctl getoption decoration:rounding_power -j"]
    stdout: StdioCollector {
      onStreamFinished: {
        var col = /"gradient"\s*:\s*"([0-9a-fA-F]{8})/.exec(this.text)
        if (col) root.themeBorder = "#" + col[1].slice(2)
        var size = /"int"\s*:\s*(\d+)/.exec(this.text.slice(this.text.indexOf("border_size")))
        if (size) root.borderSize = parseInt(size[1])
        var round = /"int"\s*:\s*(\d+)/.exec(this.text.slice(this.text.indexOf("decoration:rounding")))
        if (round) root.rounding = parseInt(round[1])
        var power = /"float"\s*:\s*([0-9.]+)/.exec(this.text.slice(this.text.indexOf("rounding_power")))
        if (power) root.roundingPower = Math.max(1, parseFloat(power[1]))
      }
    }
  }

  // Follow the active window immediately on Hyprland events, and poll gently
  // while recording for drags and resizes that send no event.
  Connections {
    target: Hyprland
    enabled: root.recording
    function onRawEvent(event) {
      var n = event.name
      if (n === "activewindowv2" || n === "movewindowv2" || n === "openwindow" || n === "closewindow"
          || n === "changefloatingmode" || n === "fullscreen" || n === "workspacev2" || n === "focusedmonv2")
        root.refreshWindows()
    }
  }
  Timer {
    interval: 100
    repeat: true
    running: root.recording
    onTriggered: Hyprland.refreshToplevels()
  }

  // ---- Where to draw ------------------------------------------------------------
  // The active window's inside (within its border) in the focused monitor's
  // logical coordinates; empty when no window has focus.
  readonly property var target: {
    var mon = Hyprland.focusedMonitor ? Hyprland.focusedMonitor.lastIpcObject : null
    var monX = mon && mon.x !== undefined ? mon.x : 0
    var monY = mon && mon.y !== undefined ? mon.y : 0
    var top = Hyprland.activeToplevel
    var ipc = top ? top.lastIpcObject : null
    if (ipc && ipc.at && ipc.size && ipc.size[0] > 0 && ipc.size[1] > 0
        && (!mon || ipc.monitor === undefined || ipc.monitor === mon.id)) {
      return { x: ipc.at[0] - monX, y: ipc.at[1] - monY, w: ipc.size[0], h: ipc.size[1], found: true }
    }
    return { x: 0, y: 0, w: 0, h: 0, found: false }
  }

  OverlayWindow {
    id: window
    shown: root.recording
    shownKeyboardFocus: WlrKeyboardFocus.None
    WlrLayershell.namespace: "onesound-glow"
    // Visual only: an empty input region lets every click through.
    mask: Region {}

    WindowGlow { effect: root }
  }
}
