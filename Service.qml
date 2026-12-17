import QtQuick
import QtQuick.Shapes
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

    Item {
      id: stage
      anchors.fill: parent
      visible: root.target.found

      // Inner rectangle the glow lives in (just inside the window border).
      readonly property real x0: root.target.x
      readonly property real y0: root.target.y
      readonly property real x1: root.target.x + root.target.w
      readonly property real y1: root.target.y + root.target.h

      // One frame: for each layer, [window outline, wavy inner edge]. Filled
      // even-odd, each pair is a ring; stacked, the rings fade inward.
      readonly property int layers: 5
      property var rings: [[], [], [], [], []]

      // A point on a rounded rectangle at fraction `f` (0..1) of its outline,
      // clockwise from the end of the top-left corner, with the inward normal.
      // Corners follow Hyprland's shape: a superellipse of radius `r` and
      // power `pw` (decoration:rounding_power; 2 is a circle).
      function outlineAt(f, x0, y0, w, h, r, pw) {
        var sw = Math.max(0, w - 2 * r), sh = Math.max(0, h - 2 * r), arc = Math.PI * r / 2
        var L = 2 * (sw + sh) + 4 * arc
        var s = (((f % 1) + 1) % 1) * L
        function corner(cx, cy, ax, ay, bx, by, u) {
          var th = u * Math.PI / 2, e = 2 / pw
          var ca = Math.pow(Math.cos(th), e), cb = Math.pow(Math.sin(th), e)
          var ga = Math.pow(ca, pw - 1), gb = Math.pow(cb, pw - 1)
          var nx = ax * ga + bx * gb, ny = ay * ga + by * gb, nl = Math.sqrt(nx * nx + ny * ny) || 1
          return { x: cx + r * (ax * ca + bx * cb), y: cy + r * (ay * ca + by * cb), nx: -nx / nl, ny: -ny / nl }
        }
        if (s < sw) return { x: x0 + r + s, y: y0, nx: 0, ny: 1 }
        s -= sw
        if (s < arc) return corner(x0 + w - r, y0 + r, 0, -1, 1, 0, s / arc)
        s -= arc
        if (s < sh) return { x: x0 + w, y: y0 + r + s, nx: -1, ny: 0 }
        s -= sh
        if (s < arc) return corner(x0 + w - r, y0 + h - r, 1, 0, 0, 1, s / arc)
        s -= arc
        if (s < sw) return { x: x0 + w - r - s, y: y0 + h, nx: 0, ny: -1 }
        s -= sw
        if (s < arc) return corner(x0 + r, y0 + h - r, 0, 1, -1, 0, s / arc)
        s -= arc
        if (s < sh) return { x: x0, y: y0 + h - r - s, nx: 1, ny: 0 }
        s -= sh
        return corner(x0 + r, y0 + r, -1, 0, 0, -1, Math.min(1, s / arc))
      }
      function outlineLength(w, h, r) { return 2 * (w - 2 * r + h - 2 * r) + Math.PI * r * 2 }

      function rebuild() {
        var x0 = stage.x0, y0 = stage.y0, w = stage.x1 - stage.x0, h = stage.y1 - stage.y0
        if (w <= 60 || h <= 60) return
        var ro = Math.min(root.rounding, w / 2, h / 2), pw = root.roundingPower
        // Outer edge: the window's own outline, 1 px under the border so the
        // anti-aliased edge leaves no gap against it.
        var bleed = 1
        var L = outlineLength(w, h, ro)
        var n = Math.max(64, Math.round(L / root.step))
        var outer = [], i, f, p
        for (i = 0; i <= n; i++) {
          p = outlineAt(i / n, x0 - bleed, y0 - bleed, w + 2 * bleed, h + 2 * bleed, ro + bleed, pw)
          outer.push(Qt.point(p.x, p.y))
        }
        // Whole numbers of waves around the outline, so there is no seam.
        var k1 = Math.max(1, Math.round(L * 0.021 / (2 * Math.PI)))
        var k2 = Math.max(1, Math.round(L * 0.0083 / (2 * Math.PI)))
        var k3 = Math.max(1, Math.round(L * 0.027 / (2 * Math.PI)))
        var t = root.phase, lvl = Style.reduceMotion ? 0.45 : (root.preview ? 0.6 + 0.3 * Math.sin(t * 7) : root.shownLevel)
        var depth = []
        for (i = 0; i <= n; i++) {
          f = i / n
          var wave = 0.55 + 0.25 * Math.sin(2 * Math.PI * k1 * f - t * 2.6)
                          + 0.20 * Math.sin(2 * Math.PI * k2 * f + t * 1.5)
          var ripple = 0.75 + 0.25 * Math.sin(2 * Math.PI * k3 * f + t * 3.3)
          depth.push(root.calm * ripple + root.reach * lvl * wave)
        }
        // Inner edge of each layer: the outline inset by that layer's share of
        // the depth, its corners growing by the same amount, so the wave keeps
        // its size around the corners and shrinks with the voice everywhere.
        var out = []
        for (var l = 1; l <= stage.layers; l++) {
          var share = l / stage.layers, inner = []
          for (i = 0; i <= n; i++) {
            var d = depth[i] * share
            var rd = Math.max(0, Math.min(ro + d, (w - 2 * d) / 2, (h - 2 * d) / 2))
            p = outlineAt(i / n, x0 + d, y0 + d, w - 2 * d, h - 2 * d, rd, pw)
            inner.push(Qt.point(p.x, p.y))
          }
          out.push([outer, inner])
        }
        stage.rings = out
      }

      // Each layer adds a little of the border colour; where they all overlap,
      // at the border, it is strongest, fading to nothing at the wave's crest.
      readonly property color layerColor: Qt.rgba(root.borderColor.r, root.borderColor.g, root.borderColor.b,
                                                  1 - Math.pow(1 - root.edgeOpacity, 1 / layers))

      Shape {
        anchors.fill: parent
        preferredRendererType: Shape.CurveRenderer
        ShapePath { fillRule: ShapePath.OddEvenFill; strokeWidth: -1; strokeColor: "transparent"; fillColor: stage.layerColor; PathMultiline { paths: stage.rings[0] } }
        ShapePath { fillRule: ShapePath.OddEvenFill; strokeWidth: -1; strokeColor: "transparent"; fillColor: stage.layerColor; PathMultiline { paths: stage.rings[1] } }
        ShapePath { fillRule: ShapePath.OddEvenFill; strokeWidth: -1; strokeColor: "transparent"; fillColor: stage.layerColor; PathMultiline { paths: stage.rings[2] } }
        ShapePath { fillRule: ShapePath.OddEvenFill; strokeWidth: -1; strokeColor: "transparent"; fillColor: stage.layerColor; PathMultiline { paths: stage.rings[3] } }
        ShapePath { fillRule: ShapePath.OddEvenFill; strokeWidth: -1; strokeColor: "transparent"; fillColor: stage.layerColor; PathMultiline { paths: stage.rings[4] } }
      }

      Timer {
        interval: 180
        triggeredOnStart: true
        running: root.recording && stage.visible && Style.reduceMotion
        repeat: true
        onTriggered: stage.rebuild()
      }
      FrameAnimation {
        running: root.recording && stage.visible && !Style.reduceMotion
        onTriggered: {
          if (!Style.reduceMotion) root.phase += frameTime
          // Ease the drawn level toward the microphone so it moves without jitter.
          root.shownLevel += (root.level - root.shownLevel) * Math.min(1, frameTime * 14)
          stage.rebuild()
        }
      }

      opacity: root.recording ? 1 : 0
      Behavior on opacity { NumberAnimation { duration: Style.duration(140); easing.type: Easing.OutCubic } }
    }
  }
}
