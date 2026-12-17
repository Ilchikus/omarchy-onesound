// Compile with macos/Output.swift only. No Core Audio calls or live settings.
import CoreAudio
import Foundation

let linkName = "test"
let duckFactor: Float32 = 0.4
let fadeSeconds = 0.0
var current: AudioDeviceID? = 1
var uids: [AudioDeviceID: String] = [:]
var volumes: [AudioDeviceID: Float32] = [:]
var steps: Float32 = 0
var published: [Change] = []
var writes = 0

func now() -> Double { ProcessInfo.processInfo.systemUptime }
func logLine(_ text: String) { print(text) }
func defaultOutputDevice() -> AudioDeviceID? { current }
func deviceUID(_ id: AudioDeviceID) -> String? { uids[id] }
func getVolume(_ id: AudioDeviceID) -> Float32? { volumes[id] }
func getMute(_ id: AudioDeviceID) -> Bool? { false }
func setMute(_ id: AudioDeviceID, _ value: Bool) -> Bool { true }
func setVolume(_ id: AudioDeviceID, _ value: Float32) -> Bool {
    guard volumes[id] != nil else { return false }
    writes += 1
    volumes[id] = steps == 0 ? value : (value * steps).rounded() / steps
    return true
}

let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
defer { try? FileManager.default.removeItem(at: folder) }
let file = folder.appendingPathComponent("ducked.json")

func fresh() -> Ducker {
    try? FileManager.default.removeItem(at: file)
    current = 1
    uids = [1: "headphones", 2: "speakers"]
    volumes = [1: 0.8, 2: 0.65]
    steps = 0
    published = []
    writes = 0
    return Ducker(stateFile: file)
}

func verify(_ id: AudioDeviceID, _ expected: Float32, line: UInt = #line) {
    precondition(abs((volumes[id] ?? -1) - expected) < 0.0001,
                 "Unexpected volume for device \(id) at line \(line)")
}

func run(_ label: String, _ test: (Ducker) throws -> Void) rethrows {
    try test(fresh())
    print("PASS", label)
}

run("a changed slider overrides crash recovery") { d in
    volumes[1] = 0.90
    d.update(true)
    verify(1, 0.36)
    volumes[1] = 0.12
    let before = writes
    Ducker(stateFile: file).update(false)
    verify(1, 0.12)
    precondition(writes == before)
}

run("an untouched slider is restored after a crash") { d in
    d.update(true)
    verify(1, 0.32)
    Ducker(stateFile: file).update(false)
    verify(1, 0.80)
    precondition(!FileManager.default.fileExists(atPath: file.path))
}

try run("legacy recovery records do not authorize a volume increase") { _ in
    volumes[1] = 0.12
    try Data(#"{"uid":"headphones","volume":0.9}"#.utf8).write(to: file)
    Ducker(stateFile: file).update(false)
    verify(1, 0.12)
    precondition(writes == 0)
}

run("switching outputs during dictation restores the first and ducks the second") { d in
    let sync = OutputSync(d) { published.append($0) }
    sync.tick()
    d.update(true)
    verify(1, 0.32)
    current = 2
    sync.tick()
    d.update(true)
    verify(1, 0.80)
    verify(2, 0.26)
    d.update(false)
    sync.tick()
    verify(2, 0.65)
    precondition(published.isEmpty)
}

run("a reused device ID cannot publish the new route or accept an old volume") { d in
    let sync = OutputSync(d) { published.append($0) }
    sync.tick()
    volumes[1] = 0.45
    sync.tick()
    precondition(published.count == 1)
    let stale = Change(sender: "peer", field: .volume, value: 9000, rev: published[0].rev - 1)
    uids[1] = "replacement"
    volumes[1] = 0.12
    sync.tick()
    precondition(published.count == 1)
    sync.receive(stale)
    verify(1, 0.12)
    current = 2
    sync.tick()
    sync.receive(stale)
    verify(2, 0.65)
}

run("unplug, ID reuse and reconnect work with volume sync disabled") { d in
    d.update(true)
    let lowered = volumes[1]
    current = nil
    uids[1] = nil
    volumes[1] = nil
    d.update(true)
    current = 1
    uids[1] = "other"
    volumes[1] = 0.55
    d.update(true)
    verify(1, 0.22)
    d.update(false)
    verify(1, 0.55)
    current = 3
    uids[3] = "headphones"
    volumes[3] = lowered
    d.update(false)
    verify(3, 0.80)
    precondition(!FileManager.default.fileExists(atPath: file.path))
}

run("manual changes survive a route switch and a later restore") { d in
    d.update(true)
    volumes[1] = 0.15
    d.update(true)
    d.update(true)
    verify(1, 0.15)
    current = 2
    d.update(true)
    verify(1, 0.15)
    verify(2, 0.26)
    d.update(false)
    verify(2, 0.65)
}

run("hardware rounding cannot publish a temporary dip") { d in
    steps = 16
    volumes[1] = 0.75
    let sync = OutputSync(d) { published.append($0) }
    sync.tick()
    d.update(true, seconds: 0.12)
    sync.tick()
    verify(1, 0.3125)
    d.update(false, seconds: 0.12)
    sync.tick()
    verify(1, 0.75)
    precondition(published.isEmpty)
}

run("rounded remote writes during and after a dip do not echo") { d in
    steps = 16
    volumes[1] = 0.75
    let sync = OutputSync(d) { published.append($0) }
    sync.tick()
    d.update(true)
    sync.receive(Change(sender:"peer", field:.volume, value:6000, rev:1))
    verify(1, 0.25)
    sync.tick()
    d.update(false)
    verify(1, 0.625)
    sync.tick()
    sync.receive(Change(sender:"peer", field:.volume, value:4000, rev:2))
    verify(1, 0.375)
    sync.tick()
    precondition(published.isEmpty)
    volumes[1] = 0.50
    sync.tick()
    precondition(published.count == 1 && published[0].value == 5000)
}

run("manual volume overrides ducking and is shared exactly once") { d in
    let sync = OutputSync(d) { published.append($0) }
    sync.tick()
    d.update(true)
    volumes[1] = 0.43
    sync.tick()
    d.update(true)
    d.update(false)
    sync.tick()
    verify(1, 0.43)
    precondition(published.count == 1 && published[0].value == 4300)
}
