import CoreAudio
import Darwin
import Foundation

// The mixer functions live in main.swift. Tests link this file against a
// simulated mixer so they can exercise recovery without touching speakers.
final class Ducker {
    private struct Route: Equatable {
        let id: AudioDeviceID
        let uid: String
    }

    private struct Dip: Codable {
        let base: Float32
        let applied: Float32
    }

    private let stateFile: URL
    private var pending: [String: Dip] = [:]
    private var route: Route?
    var outputUID: String? { route?.uid }
    private var manualOverride = false
    // A requested 60% might read back as 62.5% on stepped hardware. Remember
    // both until the slider actually moves, including after a restore.
    private var acknowledged: Dip?
    private var nextWarning = 0.0

    init(stateFile: URL) {
        self.stateFile = stateFile
        guard let data = try? Data(contentsOf: stateFile) else { return }
        // Old records lacked a readback. They cannot prove that the slider
        // still belongs to OneSound, so never restore a volume from them.
        if let saved = try? JSONDecoder().decode([String: Dip].self, from: data) {
            pending = saved.filter { (0...1).contains($0.value.base) && (0...1).contains($0.value.applied) }
        }
        if pending.isEmpty { persist() }
    }

    private func persist() {
        do {
            if pending.isEmpty {
                if FileManager.default.fileExists(atPath: stateFile.path) {
                    try FileManager.default.removeItem(at: stateFile)
                }
            } else {
                try JSONEncoder().encode(pending).write(to: stateFile, options: .atomic)
            }
        } catch {
            if now() >= nextWarning {
                logLine("Could not save volume recovery state.")
                nextWarning = now() + 60
            }
        }
    }

    private func matches(_ value: Float32, _ expected: Float32) -> Bool {
        abs(value - expected) < 0.0001
    }

    private func relinquish(_ output: Route) {
        pending.removeValue(forKey: output.uid)
        acknowledged = nil
        manualOverride = true
        persist()
    }

    // Only touch an old endpoint when its stable UID and the current slider
    // both match. An unplugged device keeps its record until it returns.
    private func restore(_ output: Route, seconds: Double) {
        guard let dip = pending[output.uid], deviceUID(output.id) == output.uid,
              let current = getVolume(output.id) else { return }
        guard matches(current, dip.applied) else { relinquish(output); return }
        fade(output, from: current, to: dip.base, base: dip.base, seconds: seconds, restoring: true)
    }

    @discardableResult
    func outputDevice() -> AudioDeviceID? {
        let dev = defaultOutputDevice()
        let next = dev.flatMap { id in deviceUID(id).map { Route(id: id, uid: $0) } }
        if route != next {
            if let previous = route { restore(previous, seconds: 0) }
            route = next
            acknowledged = nil
            manualOverride = false
            if let current = route { restore(current, seconds: 0) }
        }
        return dev
    }

    // Core Audio can quantize writes. Never substitute the requested level
    // for the value the mixer actually accepted.
    private func write(_ dev: AudioDeviceID, _ value: Float32) -> Float32? {
        guard setVolume(dev, value) else { return nil }
        return getVolume(dev)
    }

    private func fade(_ output: Route, from: Float32, to: Float32, base: Float32,
                      seconds: Double, restoring: Bool) {
        let steps = max(1, Int((seconds / 0.02).rounded()))
        var expected = from
        for i in 1...steps {
            guard deviceUID(output.id) == output.uid,
                  let current = getVolume(output.id) else { return }
            if !restoring && defaultOutputDevice() != output.id { return }
            guard matches(current, expected) else { relinquish(output); return }
            var t = Float32(i) / Float32(steps)
            t = t * t * (3 - 2 * t)
            let target = i == steps ? to : from + (to - from) * t
            guard let actual = write(output.id, target) else { return }
            expected = actual
            let sample = Dip(base: base, applied: actual)
            if restoring && i == steps {
                pending.removeValue(forKey: output.uid)
                acknowledged = sample
            } else {
                pending[output.uid] = sample
                acknowledged = nil
            }
            persist()
            if i < steps { usleep(20_000) }
        }
    }

    func baseVolume(_ dev: AudioDeviceID) -> Float32? {
        guard let current = getVolume(dev) else { return nil }
        if let output = route, output.id == dev, let dip = pending[output.uid] {
            if matches(current, dip.applied) { return dip.base }
            // A manual adjustment overrides both the dip and its later restore.
            relinquish(output)
        }
        if let sample = acknowledged, matches(current, sample.applied) { return sample.base }
        acknowledged = nil
        return current
    }

    func setBaseVolume(_ dev: AudioDeviceID, _ base: Float32) -> Bool {
        guard dev == defaultOutputDevice() else { return false }
        if let output = route, output.id == dev, pending[output.uid] != nil {
            guard deviceUID(dev) == output.uid, let actual = write(dev, base * duckFactor) else { return false }
            pending[output.uid] = Dip(base: base, applied: actual)
            persist()
        } else {
            guard let actual = write(dev, base) else { return false }
            acknowledged = Dip(base: base, applied: actual)
        }
        return true
    }

    // Follow output changes even when shared volume controls are disabled.
    func update(_ wanted: Bool, seconds: Double = fadeSeconds) {
        outputDevice()
        guard let output = route else { return }
        if !wanted || duckFactor >= 1 {
            restore(output, seconds: seconds)
            manualOverride = false
            return
        }
        guard !manualOverride else { return }
        if pending[output.uid] != nil {
            // Detect an override even when OutputSync is disabled.
            _ = baseVolume(output.id)
            return
        }
        guard let base = baseVolume(output.id), let current = getVolume(output.id) else { return }
        fade(output, from: current, to: base * duckFactor, base: base, seconds: seconds, restoring: false)
    }
}

// MARK: - Shared output controls
let volumeScale = 10_000
let clockWindow = 30_000_000  // microseconds

func wallUS() -> Int { Int(Date().timeIntervalSince1970 * 1_000_000) }

enum Control: String {
    case volume, mute
}

struct Change {
    let sender: String
    let field: Control
    let value: Int
    let rev: Int
}

final class OutputSync {
    private let ducker: Ducker
    private let send: (Change) -> Void
    private var device: AudioDeviceID?
    private var uid: String?
    private var last: [Control: Int] = [:]
    private var latest: [Control: Change] = [:]
    private var localControls = Set<Control>()
    private var nextAnnouncement = 0.0

    init(_ ducker: Ducker, send: @escaping (Change) -> Void) {
        self.ducker = ducker
        self.send = send
    }

    private func sample(_ field: Control, _ value: Int) {
        defer { last[field] = value }
        guard let previous = last[field], previous != value else { return }
        let rev = max(wallUS(), (latest[field]?.rev ?? 0) + 1)
        let change = Change(sender: linkName, field: field, value: value, rev: rev)
        latest[field] = change
        localControls.insert(field)
        send(change)
    }

    @discardableResult
    func observe() -> AudioDeviceID? {
        let dev = ducker.outputDevice()
        if device != dev || uid != ducker.outputUID {
            device = dev
            uid = ducker.outputUID
            // A new route starts with its own levels. Keep the revision
            // history so an old packet cannot overwrite that baseline.
            last.removeAll()
            localControls.removeAll()
        }
        guard let dev else { return nil }
        if let base = ducker.baseVolume(dev) {
            sample(.volume, Int((base * Float32(volumeScale)).rounded()))
        }
        if let muted = getMute(dev) {
            sample(.mute, muted ? 1 : 0)
        }
        return dev
    }

    private func newer(_ change: Change) -> Bool {
        guard let old = latest[change.field] else { return true }
        return (change.rev, change.sender) > (old.rev, old.sender)
    }

    func receive(_ change: Change) {
        guard newer(change), let dev = observe(), newer(change) else { return }
        let field = change.field
        if last[field] != change.value {
            switch field {
            case .mute:
                guard setMute(dev, change.value != 0) else { return }
            case .volume:
                guard ducker.setBaseVolume(dev, Float32(change.value) / Float32(volumeScale)) else { return }
            }
            last[field] = change.value
        }
        latest[field] = change
        localControls.remove(field)
    }

    func tick() {
        observe()
        if now() >= nextAnnouncement {
            nextAnnouncement = now() + 3
            for change in latest.values where localControls.contains(change.field) && last[change.field] == change.value {
                send(change)
            }
        }
    }
}
