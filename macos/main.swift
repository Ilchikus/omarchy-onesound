import AudioToolbox
import CoreAudio
import CryptoKit
import Darwin
import Foundation

// MARK: - Settings

func logLine(_ s: String) {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    print("\(f.string(from: Date())) \(s)")
    fflush(stdout)
}

let envPath = NSString(string: "~/.config/onesound/mac.env").expandingTildeInPath
func loadEnvFile(_ path: String) -> [String: String] {
    var out: [String: String] = [:]
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return out }
    for raw in text.split(whereSeparator: \.isNewline) {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.isEmpty || line.hasPrefix("#") { continue }
        guard let eq = line.firstIndex(of: "=") else { continue }
        let key = line[..<eq].trimmingCharacters(in: .whitespaces)
        var value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        if value.count >= 2, let q = value.first, q == "\"" || q == "'", value.last == q {
            value = String(value.dropFirst().dropLast())
        }
        out[key] = value
    }
    return out
}

let fileEnv = loadEnvFile(envPath)

func setting(_ key: String, _ fallback: String) -> String {
    if let v = fileEnv[key], !v.isEmpty { return v }
    return fallback
}

func settingDouble(_ key: String, _ fallback: Double) -> Double {
    guard let value = Double(setting(key, String(fallback))), value.isFinite else { return fallback }
    return value
}

let bundlePrefix = setting("BUNDLE_PREFIX", "com.gizmolabs.openwhispr")
let duckFactor = Float32(max(0, min(100, settingDouble("LEVEL", 40))) / 100)
let fadeSeconds = min(1000, max(0, settingDouble("FADE_MS", 250))) / 1000
let syncTalk = setting("SYNC_TALK", "1") != "0"
let syncVolume = setting("SYNC_VOLUME", "1") != "0"
let linkName = setting("ID", "")
func now() -> Double { ProcessInfo.processInfo.systemUptime }

// MARK: - Core Audio helpers

func address(_ selector: AudioObjectPropertySelector,
             _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

func getUInt32(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
    var addr = address(selector)
    var value: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    return AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &value) == noErr ? value : nil
}

func getString(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    var addr = address(selector)
    var ref: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &ref) == noErr, let r = ref else { return nil }
    return r.takeRetainedValue() as String
}

func audioProcesses() -> [AudioObjectID] {
    let system = AudioObjectID(kAudioObjectSystemObject)
    var addr = address(kAudioHardwarePropertyProcessObjectList)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
    return ids
}

/// True while OpenWhispr (or one of its helper processes) is recording from a microphone.
func openWhisprRecording() -> Bool {
    audioProcesses().contains { p in
        guard let bundle = getString(p, kAudioProcessPropertyBundleID), bundle.hasPrefix(bundlePrefix) else { return false }
        return getUInt32(p, kAudioProcessPropertyIsRunningInput) == 1
    }
}

func defaultOutputDevice() -> AudioDeviceID? {
    let id = getUInt32(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice)
    return (id ?? 0) == 0 ? nil : id
}

func deviceUID(_ dev: AudioDeviceID) -> String? { getString(dev, kAudioDevicePropertyDeviceUID) }

func getVolume(_ dev: AudioDeviceID) -> Float32? {
    var addr = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput)
    guard AudioObjectHasProperty(dev, &addr) else { return nil }
    var value: Float32 = 0
    var size = UInt32(MemoryLayout<Float32>.size)
    return AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &value) == noErr ? value : nil
}

@discardableResult
func setVolume(_ dev: AudioDeviceID, _ volume: Float32) -> Bool {
    var addr = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyScopeOutput)
    var settable: DarwinBoolean = false
    guard AudioObjectIsPropertySettable(dev, &addr, &settable) == noErr, settable.boolValue else { return false }
    var value = max(0, min(1, volume))
    return AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) == noErr
}

func getMute(_ dev: AudioDeviceID) -> Bool? {
    var addr = address(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput)
    var value: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &value) == noErr else { return nil }
    return value != 0
}

func setMute(_ dev: AudioDeviceID, _ muted: Bool) -> Bool {
    var addr = address(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput)
    var value: UInt32 = muted ? 1 : 0
    return AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
}

// MARK: - Lowering the volume

/// A temporary fade changes the Mac's real slider. Keep the unducked level
/// separate so it is the only one shared with other machines.
final class Ducker {
    private var device: AudioDeviceID?
    private var original: Float32 = 0
    private var nextWarning = 0.0
    private var lastSet: Float32 = 0
    private(set) var active = false
    private let stateFile: String = {
        let dir = NSString(string: "~/Library/Application Support/OneSound").expandingTildeInPath
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir + "/ducked.json"
    }()

    func recoverFromCrash() {
        guard let data = FileManager.default.contents(atPath: stateFile),
              let saved = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let uid = saved["uid"] as? String, let vol = (saved["volume"] as? NSNumber)?.floatValue
        else { return }
        if let dev = defaultOutputDevice(), deviceUID(dev) == uid {
            setVolume(dev, vol)
            logLine("restored the volume left lowered by an earlier run (\(Int(vol * 100))%)")
        }
        try? FileManager.default.removeItem(atPath: stateFile)
    }

    private func save(_ dev: AudioDeviceID, _ volume: Float32) {
        if let uid = deviceUID(dev),
           let data = try? JSONSerialization.data(withJSONObject: ["uid": uid, "volume": volume]) {
            try? data.write(to: URL(fileURLWithPath: stateFile), options: .atomic)
        }
    }

    private func release() {
        device = nil
        try? FileManager.default.removeItem(atPath: stateFile)
    }

    private func fade(_ dev: AudioDeviceID, from: Float32, to: Float32, seconds: Double) {
        let steps = max(1, Int((seconds / 0.02).rounded()))
        lastSet = from
        for i in 1...steps {
            // A key press during the fade must survive the remaining steps.
            guard dev == defaultOutputDevice(), let current = getVolume(dev),
                  abs(current - lastSet) < 0.001 else { release(); return }
            var t = Float32(i) / Float32(steps)
            t = t * t * (3 - 2 * t)
            let level = from + (to - from) * t
            guard setVolume(dev, level) else { release(); return }
            lastSet = level
            if i < steps { usleep(20_000) }
        }
    }

    /// The work queue serializes fades, sampling and incoming writes.
    func baseVolume(_ dev: AudioDeviceID) -> Float32? {
        guard let current = getVolume(dev) else { return nil }
        if let ducked = device {
            if dev == ducked && abs(current - lastSet) < 0.001 { return original }
            // A manual adjustment overrides this dip, including its later restore.
            release()
        }
        return current
    }

    func setBaseVolume(_ dev: AudioDeviceID, _ base: Float32) -> Bool {
        guard device == dev else { return setVolume(dev, base) }
        let target = base * duckFactor
        guard setVolume(dev, target) else { return false }
        original = base
        lastSet = target
        save(dev, base)
        return true
    }

    func lower() {
        guard !active, let dev = defaultOutputDevice(), let vol = getVolume(dev) else {
            if !active && now() >= nextWarning {
                logLine("Output has no adjustable volume.")
                nextWarning = now() + 60
            }
            return
        }
        device = dev
        original = vol
        active = true
        save(dev, vol)
        fade(dev, from: vol, to: vol * duckFactor, seconds: fadeSeconds)
    }

    func restore(seconds: Double = fadeSeconds) {
        guard active else { return }
        active = false
        defer { release() }
        guard let dev = device, dev == defaultOutputDevice(), let current = getVolume(dev),
              abs(current - lastSet) < 0.001 else { return }
        fade(dev, from: current, to: original, seconds: seconds)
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
    private var last: [Control: Int] = [:]
    private var latest: [Control: Change] = [:]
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
        send(change)
    }

    @discardableResult
    func observe() -> AudioDeviceID? {
        guard let dev = defaultOutputDevice() else { return nil }
        if device != dev {
            device = dev
            last.removeAll() // device switches are not slider movements
            latest = latest.filter { $0.value.sender != linkName }
        }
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
    }

    func tick() {
        observe()
        if now() >= nextAnnouncement {
            nextAnnouncement = now() + 3
            for change in latest.values where change.sender == linkName && last[change.field] == change.value {
                send(change)
            }
        }
    }
}

// MARK: - Main loop. Mixer sampling, fades and packet processing are serialized.
umask(0o077)
let group: Group?
do {
    if syncVolume || syncTalk {
        guard let port = UInt16(setting("PORT", "47812")), port > 0 else { throw GroupError.badAddress }
        let targets = setting("PEERS", "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        group = try Group(id: linkName, secret: setting("KEY", ""), peers: targets,
                          discover: setting("DISCOVER", "1") != "0", port: port)
    } else {
        group = nil
    }
} catch {
    logLine("Cannot start OneSound (\(error)). Check mac.env and the UDP port.")
    exit(1)
}
let ducker = Ducker()
ducker.recoverFromCrash()
let output = OutputSync(ducker) { group?.publish($0) }
var nextMic = 0.0
var recording = false
let timer = DispatchSource.makeTimerSource(queue: .main)
timer.schedule(deadline: .now(), repeating: .milliseconds(65), leeway: .milliseconds(10))
timer.setEventHandler {
    if now() >= nextMic {
        recording = openWhisprRecording()
        nextMic = now() + 0.18
    }
    if syncVolume { output.tick() }
    let remote = group?.tick(recording, output: output) ?? false
    if remote || recording {
        if !ducker.active && duckFactor < 1 { ducker.lower() }
    } else if ducker.active {
        ducker.restore()
    }
}
let signals = [SIGTERM, SIGINT, SIGHUP].map { sig -> DispatchSourceSignal in
    signal(sig, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    source.setEventHandler {
        group?.stop()
        ducker.restore(seconds: 0)
        exit(0)
    }
    source.resume()
    return source
}
logLine("OneSound started.")
timer.resume()
RunLoop.main.run()
