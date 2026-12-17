import QtQuick
import QtQuick.Shapes
import qs.Commons

Item {
  id: stage
  required property var effect
  property bool animate: true
  anchors.fill: parent
  visible: effect.target.found

  // Inner rectangle the glow lives in (just inside the window border).
  readonly property real x0: effect.target.x
  readonly property real y0: effect.target.y
  readonly property real x1: effect.target.x + effect.target.w
  readonly property real y1: effect.target.y + effect.target.h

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
    var ro = Math.min(effect.rounding, w / 2, h / 2), pw = effect.roundingPower
    // Outer edge: the window's own outline, 1 px under the border so the
    // anti-aliased edge leaves no gap against it.
    var bleed = 1
    var L = outlineLength(w, h, ro)
    var n = Math.max(64, Math.round(L / effect.step))
    var outer = [], i, f, p
    for (i = 0; i <= n; i++) {
      p = outlineAt(i / n, x0 - bleed, y0 - bleed, w + 2 * bleed, h + 2 * bleed, ro + bleed, pw)
      outer.push(Qt.point(p.x, p.y))
    }
    // Whole numbers of waves around the outline, so there is no seam.
    var k1 = Math.max(1, Math.round(L * 0.021 / (2 * Math.PI)))
    var k2 = Math.max(1, Math.round(L * 0.0083 / (2 * Math.PI)))
    var k3 = Math.max(1, Math.round(L * 0.027 / (2 * Math.PI)))
    var t = effect.phase, lvl = Style.reduceMotion ? 0.45 : (effect.preview ? 0.6 + 0.3 * Math.sin(t * 7) : effect.shownLevel)
    var depth = []
    for (i = 0; i <= n; i++) {
      f = i / n
      var wave = 0.55 + 0.25 * Math.sin(2 * Math.PI * k1 * f - t * 2.6)
                      + 0.20 * Math.sin(2 * Math.PI * k2 * f + t * 1.5)
      var ripple = 0.75 + 0.25 * Math.sin(2 * Math.PI * k3 * f + t * 3.3)
      depth.push(effect.calm * ripple + effect.reach * lvl * wave)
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
  readonly property color layerColor: Qt.rgba(effect.borderColor.r, effect.borderColor.g, effect.borderColor.b,
                                              1 - Math.pow(1 - effect.edgeOpacity, 1 / layers))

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
    running: stage.animate && effect.recording && stage.visible && Style.reduceMotion
    repeat: true
    onTriggered: stage.rebuild()
  }
  FrameAnimation {
    running: stage.animate && effect.recording && stage.visible && !Style.reduceMotion
    onTriggered: {
      if (!Style.reduceMotion) effect.phase += frameTime
      // Ease the drawn level toward the microphone so it moves without jitter.
      effect.shownLevel += (effect.level - effect.shownLevel) * Math.min(1, frameTime * 14)
      stage.rebuild()
    }
  }

  opacity: effect.recording ? 1 : 0
  Behavior on opacity { NumberAnimation { duration: Style.duration(140); easing.type: Easing.OutCubic } }
}
