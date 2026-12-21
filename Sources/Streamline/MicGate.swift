import AppKit
import CoreAudio
import Foundation

/// Push-to-talk for another app's voice session (OpenAI's Skydive).
///
/// A voice session keeps the microphone open for as long as it runs, and nothing outside the app
/// can change that. What can be changed is what the microphone delivers: while such a session is
/// live the input device is muted, and it is unmuted only while the FX Mic's lever is held. The
/// session keeps running and hears silence between squeezes.
///
/// The mute is system-wide, so the gate takes care to undo it: when the session ends, when the
/// lever is unplugged, when the option is switched off, when Streamline quits, and at the next
/// launch if it was killed before it could.
@MainActor
final class MicGate {
    enum State { case idle, muted, open }
    private(set) var state: State = .idle
    var onChange: (State) -> Void = { _ in }
    /// Asked before the gate takes the microphone, so it never cuts off a dictation in progress.
    var mayEngage: () -> Bool = { true }

    /// Skydive never opens the microphone itself: it takes its audio through macOS's screen
    /// capture service (replayd), the same stream that gives it the screen. So a session is
    /// "the capture service is taking microphone input while Skydive is running".
    /// Change with: defaults write local.streamline.app gateApps -array <bundle id prefix>
    private let apps: [String]
    private let owner = "com.openai.sky"
    private let defaults = UserDefaults.standard
    private let enabledKey = "pushToTalk"
    private let heldKey = "gateHeld"  // device UID -> volume before the gate (-1: muted by switch)

    private var timer: Timer?
    private var leverConnected = false
    private var leverDown = false
    private var devices: [AudioObjectID] = []
    private var misses = 0
    private var heard = Set<String>()

    var enabled: Bool {
        get { defaults.bool(forKey: enabledKey) }
        set {
            defaults.set(newValue, forKey: enabledKey)
            refresh()
        }
    }

    init() {
        apps = defaults.stringArray(forKey: "gateApps") ?? ["com.apple.replayd", "com.openai.sky"]
        restoreLeftovers()
        refresh()
    }

    func leverConnection(_ connected: Bool) {
        leverConnected = connected
        if !connected { leverDown = false }
        refresh()
    }

    /// Lever squeezed. Returns true when the gate took it (a session is live).
    @discardableResult
    func press() -> Bool {
        leverDown = true
        guard state != .idle else { return false }
        setMuted(false)
        set(.open)
        return true
    }

    func release() {
        leverDown = false
        guard state == .open else { return }
        setMuted(true)
        set(.muted)
    }

    /// Give the microphone back. Safe to call at any time, including from a signal handler's queue.
    func shutdown() {
        timer?.invalidate()
        timer = nil
        disengage()
    }

    // MARK: Watching for a session

    private func refresh() {
        let watch = enabled && leverConnected
        if watch, timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.poll() }
            }
        } else if !watch {
            timer?.invalidate()
            timer = nil
            disengage()
        }
    }

    private func poll() {
        let listening = Self.listeners()
        // A trail of who takes the microphone, for checking the detection against real sessions.
        let names = Set(listening.map(\.bundle).filter { $0.hasPrefix("com.openai") || $0 == "com.apple.replayd" })
        if names != heard {
            Paster.log("gate: microphone in use by \(names.sorted().joined(separator: ", ").isEmpty ? "nobody" : names.sorted().joined(separator: ", "))")
            heard = names
        }
        let ownerRunning = NSWorkspace.shared.runningApplications.contains { ($0.bundleIdentifier ?? "").hasPrefix(owner) }
        let session = ownerRunning ? listening.filter { l in apps.contains { l.bundle.hasPrefix($0) } } : []
        if session.isEmpty {
            misses += 1
            if state != .idle, misses >= 3 { disengage() }
            return
        }
        misses = 0
        guard state == .idle, mayEngage() else { return }
        var found = Array(Set(session.flatMap(\.devices)))
        if found.isEmpty, let fallback = Self.defaultInput() { found = [fallback] }
        guard !found.isEmpty else { return }
        devices = found
        if leverDown {
            set(.open)
        } else {
            setMuted(true)
            set(.muted)
        }
    }

    private func disengage() {
        guard state != .idle || !devices.isEmpty else { return }
        setMuted(false)
        devices = []
        misses = 0
        set(.idle)
    }

    private func set(_ new: State) {
        guard new != state else { return }
        state = new
        Paster.log("gate: \(new)")
        onChange(new)
    }

    // MARK: Muting

    private func setMuted(_ muted: Bool) {
        var held = defaults.dictionary(forKey: heldKey) as? [String: Double] ?? [:]
        for device in devices {
            guard let uid = Self.string(device, kAudioDevicePropertyDeviceUID) else { continue }
            if muted {
                if Self.settable(device, kAudioDevicePropertyMute) {
                    Self.setUInt32(device, kAudioDevicePropertyMute, 1)
                    held[uid] = -1
                } else if Self.settable(device, kAudioDevicePropertyVolumeScalar) {
                    // No mute switch on this device: turn its input level to zero instead.
                    if held[uid] == nil { held[uid] = Double(Self.float(device, kAudioDevicePropertyVolumeScalar) ?? 1) }
                    Self.setFloat(device, kAudioDevicePropertyVolumeScalar, 0)
                }
            } else if let before = held.removeValue(forKey: uid) {
                Self.restore(device, before)
            }
        }
        defaults.set(held, forKey: heldKey)
    }

    /// If Streamline was killed while holding a microphone muted, undo that now.
    private func restoreLeftovers() {
        guard let held = defaults.dictionary(forKey: heldKey) as? [String: Double], !held.isEmpty else { return }
        for device in Self.ids(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices) {
            if let uid = Self.string(device, kAudioDevicePropertyDeviceUID), let before = held[uid] {
                Self.restore(device, before)
            }
        }
        defaults.removeObject(forKey: heldKey)
    }

    private static func restore(_ device: AudioObjectID, _ before: Double) {
        if before < 0 {
            setUInt32(device, kAudioDevicePropertyMute, 0)
        } else {
            setFloat(device, kAudioDevicePropertyVolumeScalar, Float32(before))
        }
    }

    // MARK: Core Audio

    private struct Listener {
        let bundle: String
        let devices: [AudioObjectID]
    }

    /// Every process that is taking audio input right now, with the input devices it uses.
    private static func listeners() -> [Listener] {
        let own = getpid()
        return ids(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList).compactMap { process in
            guard uint32(process, kAudioProcessPropertyIsRunningInput) == 1 else { return nil }
            var pid: pid_t = 0
            guard read(process, kAudioProcessPropertyPID, kAudioObjectPropertyScopeGlobal, &pid), pid != own else { return nil }
            let bundle = string(process, kAudioProcessPropertyBundleID) ?? ""
            let inputs = ids(process, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput)
            return Listener(bundle: bundle, devices: inputs)
        }
    }

    private static func defaultInput() -> AudioObjectID? {
        var device: AudioObjectID = 0
        guard read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, &device),
            device != 0
        else { return nil }
        return device
    }

    private static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, _ value: inout T) -> Bool {
        var addr = address(selector, scope)
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value) == noErr
    }

    private static func ids(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var addr = address(selector, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var list = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &list) == noErr else { return [] }
        return list
    }

    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var value: Unmanaged<CFString>?
        guard read(object, selector, kAudioObjectPropertyScopeGlobal, &value), let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func uint32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var value: UInt32 = 0
        return read(object, selector, kAudioObjectPropertyScopeGlobal, &value) ? value : nil
    }

    private static func float(_ device: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Float32? {
        var value: Float32 = 0
        return read(device, selector, kAudioObjectPropertyScopeInput, &value) ? value : nil
    }

    private static func settable(_ device: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Bool {
        var addr = address(selector, kAudioObjectPropertyScopeInput)
        var answer: DarwinBoolean = false
        guard AudioObjectHasProperty(device, &addr) else { return false }
        return AudioObjectIsPropertySettable(device, &addr, &answer) == noErr && answer.boolValue
    }

    private static func setUInt32(_ device: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: UInt32) {
        var addr = address(selector, kAudioObjectPropertyScopeInput)
        var v = value
        AudioObjectSetPropertyData(device, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &v)
    }

    private static func setFloat(_ device: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: Float32) {
        var addr = address(selector, kAudioObjectPropertyScopeInput)
        var v = value
        AudioObjectSetPropertyData(device, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &v)
    }
}
