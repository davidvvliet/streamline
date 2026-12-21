import AVFoundation
import AppKit
import FluidAudio

// MARK: - Speech model (Parakeet v2, English, on-device)

final class Transcriber {
    private var manager: AsrManager?

    func load() async throws {
        let models = try await AsrModels.downloadAndLoad(version: .v2)
        let m = AsrManager(config: .default)
        try await m.loadModels(models)
        manager = m
    }

    /// `samples` are 16 kHz mono floats.
    func transcribe(_ samples: [Float]) async throws -> String {
        guard let m = manager else { throw NSError(domain: "Streamline", code: 1, userInfo: [NSLocalizedDescriptionKey: "Model not loaded"]) }
        var audio = samples
        if audio.count < 16_000 { audio += [Float](repeating: 0, count: 16_000 - audio.count) }
        var state = TdtDecoderState.make(decoderLayers: await m.decoderLayerCount)
        return try await m.transcribe(audio, decoderState: &state).text
    }

    func transcribe(file url: URL) async throws -> String {
        guard let m = manager else { throw NSError(domain: "Streamline", code: 1) }
        var state = TdtDecoderState.make(decoderLayers: await m.decoderLayerCount)
        return try await m.transcribe(url, decoderState: &state).text
    }
}

// MARK: - Microphone capture

final class Recorder {
    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    private var samples: [Float] = []
    private let lock = NSLock()
    /// Called on the audio thread with a 0...1 loudness value.
    var onLevel: ((Float) -> Void)?

    func start() throws {
        lock.lock(); samples = []; lock.unlock()
        // A fresh engine per recording picks up whatever input device is current.
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "Streamline", code: 2, userInfo: [NSLocalizedDescriptionKey: "No microphone available"])
        }
        converter = AVAudioConverter(from: format, to: target)
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            self?.process(buffer)
        }
        engine.prepare()
        try engine.start()
        self.engine = engine
    }

    @discardableResult
    func stop() -> [Float] {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        lock.lock(); defer { lock.unlock() }
        return samples
    }

    private func process(_ buffer: AVAudioPCMBuffer) {
        guard let converter else { return }
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let data = out.floatChannelData, out.frameLength > 0 else { return }
        let chunk = Array(UnsafeBufferPointer(start: data[0], count: Int(out.frameLength)))
        lock.lock(); samples.append(contentsOf: chunk); lock.unlock()

        var sum: Float = 0
        for s in chunk { sum += s * s }
        let rms = (sum / Float(chunk.count)).squareRoot()
        let db = 20 * log10(max(rms, 1e-6))
        onLevel?(min(max((db + 50) / 40, 0), 1))
    }
}

// MARK: - Transcript cleanup (rules only)

enum Cleaner {
    static func clean(_ raw: String, replacements: [(spoken: String, written: String)]) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Filler words, with any comma or full stop attached to them.
        text = text.replacingOccurrences(
            of: #"(?i)\b(u+m+|u+h+|u+h+m+|e+r+m+|h+m+)\b[,.]?\s*"#, with: "", options: .regularExpression)
        for r in replacements where !r.spoken.isEmpty {
            let pattern = #"(?i)\b"# + NSRegularExpression.escapedPattern(for: r.spoken) + #"\b"#
            text = text.replacingOccurrences(
                of: pattern, with: NSRegularExpression.escapedTemplate(for: r.written), options: .regularExpression)
        }
        text = text.replacingOccurrences(of: #"\s+([,.!?;:])"#, with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: #"^[,.;:\s]+"#, with: "", options: .regularExpression)
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Re-capitalise sentence starts, in case a filler was removed from one.
        var out = ""
        var capitalise = true
        for ch in text {
            if capitalise, ch.isLetter { out += ch.uppercased(); capitalise = false }
            else { out.append(ch) }
            if ".!?".contains(ch) { capitalise = true } else if !ch.isWhitespace { capitalise = false }
        }
        return out
    }

    static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace }).count
    }
}

// MARK: - Insert text into the focused app

enum Paster {
    /// Press a key in the focused app, as if typed, with at most one modifier held.
    ///
    /// The modifier is pressed and released as a real key around the letter. Posting only a
    /// letter that is flagged "Command" or "Control" leaves the system believing that modifier is
    /// still down, and it then bleeds into the next simulated key: a plain Return arrived as
    /// Command-Return (iTerm's full-screen toggle) and later as Control-Return.
    static func press(_ key: CGKeyCode, modifier: Modifier? = nil) {
        let source = CGEventSource(stateID: .privateState)
        func post(_ code: CGKeyCode, down: Bool, flags: CGEventFlags) {
            let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
            event?.flags = flags
            event?.post(tap: .cghidEventTap)
        }
        let held = modifier?.flag ?? []
        if let modifier { post(modifier.key, down: true, flags: held) }
        post(key, down: true, flags: held)
        post(key, down: false, flags: held)
        if let modifier { post(modifier.key, down: false, flags: []) }
        log("key \(key) \(modifier.map { "\($0)" } ?? "plain")")
    }

    enum Modifier {
        case command, control
        var key: CGKeyCode { self == .command ? 55 : 59 }
        var flag: CGEventFlags { self == .command ? .maskCommand : .maskControl }
    }

    /// Press Return in the focused app, as if typed.
    static func pressReturn() { press(36) }

    /// A short trail of what was sent, for working out what a button did: ~/Library/Logs/Streamline-keys.log
    static func log(_ line: String) {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Streamline-keys.log")
        let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
        let text = "\(ISO8601DateFormatter().string(from: Date())) \(line) -> \(front)\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(text.utf8))
            try? handle.close()
        } else {
            try? Data(text.utf8).write(to: url)
        }
    }

    static func paste(_ text: String) {
        let pb = NSPasteboard.general
        let saved: [[(NSPasteboard.PasteboardType, Data)]] = (pb.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        }
        pb.clearContents()
        pb.setString(text, forType: .string)
        let mine = pb.changeCount

        press(9, modifier: .command)  // Command-V

        // Put the previous clipboard back, unless something else changed it meanwhile.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            guard pb.changeCount == mine else { return }
            pb.clearContents()
            let items = saved.map { entries -> NSPasteboardItem in
                let item = NSPasteboardItem()
                for (type, data) in entries { item.setData(data, forType: type) }
                return item
            }
            if !items.isEmpty { pb.writeObjects(items) }
        }
    }
}

// MARK: - Global triggers

/// Two triggers, both always active:
///   fn               tap twice to start hands-free, tap once to stop; or hold to talk, release to finish
///   fn + control     tap together to start, tap again to stop; or hold to talk, release to finish
/// Esc cancels. Pressing any other key during a hold cancels it, so shortcuts like fn+arrow are unaffected.
/// Adding control while fn is down marks the fn press as not clean, so the two triggers do not fight.
final class Hotkey {
    var isRecording: () -> Bool = { false }
    var onStart: () -> Void = {}
    var onStop: () -> Void = {}
    var onCancel: () -> Void = {}

    private var monitors: [Any] = []
    private let holdDelay: TimeInterval = 0.3

    private var fnDown = false
    private var fnClean = false
    private var fnIgnoreRelease = false
    private var fnHold = false
    private var fnDownAt: TimeInterval = 0
    private var fnGeneration = 0
    private var lastTap: TimeInterval = 0

    private var chordDown = false
    private var chordArmed = false
    private var chordHold = false
    private var chordAt: TimeInterval = 0
    private var chordGeneration = 0

    func install() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown]
        if let g = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] e in self?.handle(e) }) {
            monitors.append(g)
        }
        if let l = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] e in self?.handle(e); return e }) {
            monitors.append(l)
        }
    }

    private func handle(_ e: NSEvent) {
        if e.type == .keyDown {
            if fnHold || chordHold {
                // The modifier was being held for a shortcut, not for dictation.
                fnHold = false
                chordHold = false
                fnIgnoreRelease = true
                onCancel()
            } else if e.keyCode == 53, isRecording() {  // esc
                onCancel()
            }
            fnClean = false
            lastTap = 0
            chordArmed = false
            return
        }
        handleChord(e)
        handleFn(e)
    }

    private func handleChord(_ e: NSEvent) {
        let held = e.modifierFlags.intersection([.command, .option, .control, .shift, .function])
        if held == [.function, .control] {
            guard !chordDown else { return }
            chordDown = true
            chordArmed = true
            chordAt = e.timestamp
            guard !isRecording() else { return }
            chordGeneration += 1
            let generation = chordGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + holdDelay) { [weak self] in
                guard let self, generation == self.chordGeneration, self.chordDown, self.chordArmed,
                      !self.isRecording() else { return }
                self.chordHold = true
                self.onStart()
            }
        } else {
            chordDown = false
            if chordHold {
                chordHold = false
                chordArmed = false
                onStop()
            } else if held.isEmpty {
                if chordArmed, e.timestamp - chordAt < 0.8 {
                    if isRecording() { onStop() } else { onStart() }
                }
                chordArmed = false
            } else if !held.isSubset(of: [.function, .control]) {
                chordArmed = false
            }
        }
    }

    private func handleFn(_ e: NSEvent) {
        let now = e.timestamp
        guard e.keyCode == 63 else {  // some other modifier key
            fnClean = false
            lastTap = 0
            return
        }
        let others: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
        if e.modifierFlags.contains(.function) {
            fnDown = true
            fnDownAt = now
            fnClean = e.modifierFlags.intersection(others).isEmpty
            fnIgnoreRelease = false
            fnHold = false
            guard fnClean, !isRecording() else { return }
            if now - lastTap < 0.5 {
                // Second press of a double-tap: start hands-free straight away.
                lastTap = 0
                fnIgnoreRelease = true
                onStart()
                return
            }
            fnGeneration += 1
            let generation = fnGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + holdDelay) { [weak self] in
                guard let self, generation == self.fnGeneration, self.fnDown, self.fnClean,
                      !self.isRecording() else { return }
                self.fnHold = true
                self.lastTap = 0
                self.onStart()
            }
        } else if fnDown {
            fnDown = false
            if fnHold {
                fnHold = false
                onStop()
                return
            }
            if fnIgnoreRelease { return }
            guard fnClean else { lastTap = 0; return }
            if isRecording() {
                lastTap = 0
                onStop()
            } else {
                lastTap = now - fnDownAt < 0.4 ? now : 0
            }
        }
    }
}
