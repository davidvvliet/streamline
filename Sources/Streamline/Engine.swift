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
    static func paste(_ text: String) {
        let pb = NSPasteboard.general
        let saved: [[(NSPasteboard.PasteboardType, Data)]] = (pb.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        }
        pb.clearContents()
        pb.setString(text, forType: .string)
        let mine = pb.changeCount

        let source = CGEventSource(stateID: .combinedSessionState)
        let vKey: CGKeyCode = 9
        let down = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: vKey, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)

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

// MARK: - Global trigger

final class Hotkey {
    enum Trigger: String { case controlOption, doubleFn }

    var trigger: Trigger = .controlOption
    var isRecording: () -> Bool = { false }
    var onStart: () -> Void = {}
    var onStop: () -> Void = {}
    var onCancel: () -> Void = {}

    private var monitors: [Any] = []
    // double-fn state
    private var fnDown = false
    private var clean = false
    private var ignoreRelease = false
    private var downAt: TimeInterval = 0
    private var lastTap: TimeInterval = 0
    // chord state
    private var chordAt: TimeInterval = 0
    private var chordArmed = false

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
            if e.keyCode == 53, isRecording() { onCancel() }  // esc
            clean = false
            lastTap = 0
            chordArmed = false
            return
        }
        switch trigger {
        case .controlOption: handleChord(e)
        case .doubleFn: handleFn(e)
        }
    }

    /// Control + Option pressed together and released, with no other key in between.
    private func handleChord(_ e: NSEvent) {
        let held = e.modifierFlags.intersection([.command, .option, .control, .shift, .function])
        if held == [.control, .option] {
            chordArmed = true
            chordAt = e.timestamp
        } else if held.isEmpty {
            if chordArmed, e.timestamp - chordAt < 0.8 {
                if isRecording() { onStop() } else { onStart() }
            }
            chordArmed = false
        } else if !held.isSubset(of: [.control, .option]) {
            chordArmed = false
        }
    }

    /// fn tapped twice starts; one more tap stops.
    private func handleFn(_ e: NSEvent) {
        let now = e.timestamp
        guard e.keyCode == 63 else {  // some other modifier key
            clean = false
            lastTap = 0
            return
        }
        let others: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
        if e.modifierFlags.contains(.function) {
            fnDown = true
            downAt = now
            clean = e.modifierFlags.intersection(others).isEmpty
            ignoreRelease = false
            // Second press of a double-tap: start straight away.
            if clean, !isRecording(), now - lastTap < 0.5 {
                lastTap = 0
                ignoreRelease = true
                onStart()
            }
        } else if fnDown {
            fnDown = false
            if ignoreRelease { return }
            guard clean, now - downAt < 0.4 else { lastTap = 0; return }
            if isRecording() { lastTap = 0; onStop() } else { lastTap = now }
        }
    }
}
