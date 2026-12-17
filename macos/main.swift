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
let support = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/OneSound", isDirectory: true)
try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
let ducker = Ducker(stateFile: support.appendingPathComponent("ducked.json"))
ducker.update(false, seconds: 0)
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
    ducker.update(remote || recording)
}
let signals = [SIGTERM, SIGINT, SIGHUP].map { sig -> DispatchSourceSignal in
    signal(sig, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    source.setEventHandler {
        group?.stop()
        ducker.update(false, seconds: 0)
        exit(0)
    }
    source.resume()
    return source
}
logLine("OneSound started.")
timer.resume()
RunLoop.main.run()
