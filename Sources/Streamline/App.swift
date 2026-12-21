import AVFoundation
import AppKit
import SwiftUI

// MARK: - Floating pill shown while dictating

@MainActor
final class PillState: ObservableObject {
    enum Mode { case recording, transcribing, message(String) }
    @Published var mode: Mode = .recording
    @Published var levels = [Float](repeating: 0, count: 10)
}

struct PillView: View {
    @ObservedObject var state: PillState

    var body: some View {
        HStack(spacing: 6) {
            switch state.mode {
            case .recording:
                Circle().fill(Theme.green).frame(width: 4, height: 4)
                HStack(spacing: 2) {
                    ForEach(Array(state.levels.enumerated()), id: \.offset) { _, level in
                        Rectangle().fill(Theme.green)
                            .frame(width: 1.5, height: 2 + CGFloat(level) * 9)
                    }
                }
                .frame(height: 11)
            case .transcribing:
                Mono("Transcribing", size: 8.5)
            case .message(let text):
                Mono(text, size: 8.5, color: Theme.ink)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 20)
        // Solid black with a green outline so it stands out over dark title and tab bars.
        .background(Color.black)
        .overlay(Rectangle().stroke(Theme.green, lineWidth: 1))
        .frame(width: 180, height: 26)
    }
}

@MainActor
final class Pill {
    let state = PillState()
    private let panel: NSPanel
    private var hideWork: DispatchWorkItem?

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 180, height: 26),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .statusBar
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.contentView = NSHostingView(rootView: PillView(state: state))
    }

    func show(_ mode: PillState.Mode, hideAfter: TimeInterval? = nil) {
        hideWork?.cancel()
        state.mode = mode
        if case .recording = mode { state.levels = [Float](repeating: 0, count: state.levels.count) }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        if let screen {
            // Sit just below the menu bar. In a full-screen space the menu bar is hidden and
            // visibleFrame reaches the top edge, which would put the pill behind the notch,
            // so always clear the notch and menu-bar height.
            let frame = screen.frame
            let top = max(screen.safeAreaInsets.top, NSStatusBar.system.thickness, frame.maxY - screen.visibleFrame.maxY)
            panel.setFrameOrigin(NSPoint(x: frame.midX - 90, y: frame.maxY - top - 26 - 4))
        }
        panel.orderFrontRegardless()
        if let hideAfter {
            let work = DispatchWorkItem { [weak self] in self?.panel.orderOut(nil) }
            hideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + hideAfter, execute: work)
        }
    }

    func hide() {
        hideWork?.cancel()
        panel.orderOut(nil)
    }

    func push(level: Float) {
        state.levels.removeFirst()
        state.levels.append(level)
    }
}

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = Store()
    private let state = AppState()
    private let transcriber = Transcriber()
    private let recorder = Recorder()
    private let hotkey = Hotkey()
    private let micLever = MicLever()
    private let gate = MicGate()
    private var gateItem: NSMenuItem?
    private var termSource: DispatchSourceSignal?
    /// A transcription is on its way to being pasted; a send pressed meanwhile waits for it.
    private var transcribing = false
    private var sendAfterPaste = false
    private let pill = Pill()
    private var statusItem: NSStatusItem!
    private var window: NSWindow?
    private var startedAt = Date()
    private var targetApp = ""
    private var permissionTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenus()

        hotkey.isRecording = { [weak self] in self?.state.recording ?? false }
        hotkey.onStart = { [weak self] in self?.start() }
        hotkey.onStop = { [weak self] in self?.stop() }
        hotkey.onCancel = { [weak self] in self?.cancel() }
        hotkey.install()

        // The FX Mic's lever is a talk key and its orange button sends what was dictated.
        // While a Skydive voice session is live (and the option is on) the lever opens the
        // microphone for that session instead of dictating.
        micLever.onDown = { [weak self] in
            guard let self else { return }
            if !self.gate.press() { self.start() }
        }
        micLever.onUp = { [weak self] in
            self?.gate.release()
            self?.stop()
        }
        micLever.onConnection = { [weak self] connected in self?.gate.leverConnection(connected) }
        gate.mayEngage = { [weak self] in !(self?.state.recording ?? false) && !(self?.transcribing ?? false) }
        gate.onChange = { [weak self] new in self?.gateChanged(new) }
        // Quitting by signal (a reinstall does this) must still give the microphone back.
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { [weak self] in
            self?.gate.shutdown()
            exit(0)
        }
        term.resume()
        termSource = term
        micLever.onSend = { [weak self] in self?.send() }
        micLever.onNext = { [weak self] in self?.nextPane() }
        micLever.onClear = { [weak self] in self?.clearLine() }
        micLever.start()

        recorder.onLevel = { [weak self] level in
            DispatchQueue.main.async { self?.pill.push(level: level) }
        }

        // Ask for both permissions up front.
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            DispatchQueue.main.async { self?.state.microphone = granted }
        }
        let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        state.accessibility = AXIsProcessTrustedWithOptions(prompt)
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkPermissions() }
        }

        Task {
            do {
                try await transcriber.load()
                state.model = .ready
            } catch {
                state.model = .failed(error.localizedDescription)
            }
        }

        showDashboard()
    }

    func applicationWillTerminate(_ notification: Notification) {
        gate.shutdown()
    }

    private func gateChanged(_ new: MicGate.State) {
        switch new {
        case .muted:
            pill.show(.message("Skydive · hold lever to talk"), hideAfter: 2.5)
            setIcon("mic.slash")
        case .open:
            pill.show(.message("Mic live"))
            setIcon("mic.fill")
        case .idle:
            pill.hide()
            setIcon("asterisk")
        }
    }

    private func setIcon(_ name: String) {
        statusItem.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: "Streamline")
    }

    @objc private func toggleGate() {
        gate.enabled.toggle()
        gateItem?.state = gate.enabled ? .on : .off
    }

    private func checkPermissions() {
        let trusted = AXIsProcessTrusted()
        if trusted, !state.accessibility { hotkey.install() }  // monitors only deliver once trusted
        state.accessibility = trusted
        state.microphone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    // MARK: Dictation

    private func start() {
        guard !state.recording else { return }
        guard gate.state == .idle else {
            // The microphone is held muted for the voice session: a recording would be silence.
            pill.show(.message("Mic held for Skydive"), hideAfter: 1.6)
            return
        }
        guard state.model == .ready else {
            pill.show(.message(state.model == .loading ? "Model still loading" : "Model failed"), hideAfter: 1.6)
            return
        }
        guard state.microphone else {
            pill.show(.message("No microphone access"), hideAfter: 2)
            return
        }
        do {
            try recorder.start()
        } catch {
            pill.show(.message("Microphone error"), hideAfter: 2)
            return
        }
        startedAt = Date()
        targetApp = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
        state.recording = true
        pill.show(.recording)
        statusItem.button?.image = NSImage(systemSymbolName: "asterisk.circle.fill", accessibilityDescription: "Streamline")
    }

    private func stop() {
        guard state.recording else { return }
        let samples = recorder.stop()
        state.recording = false
        statusItem.button?.image = NSImage(systemSymbolName: "asterisk", accessibilityDescription: "Streamline")
        let duration = Double(samples.count) / 16_000
        guard duration > 0.3 else { pill.hide(); return }
        pill.show(.transcribing)
        transcribing = true
        let replacements = store.replacements.map { (spoken: $0.spoken, written: $0.written) }
        let app = targetApp
        Task {
            defer { transcribing = false; sendAfterPaste = false }
            do {
                let raw = try await transcriber.transcribe(samples)
                let text = Cleaner.clean(raw, replacements: replacements)
                guard !text.isEmpty else {
                    pill.show(.message("No speech heard"), hideAfter: 1.4)
                    return
                }
                store.add(text: text, duration: duration, app: app)
                if AXIsProcessTrusted() {
                    Paster.paste(text + " ")
                    pill.hide()
                    if sendAfterPaste {
                        // Give the app a moment to take the paste before Return follows it.
                        try? await Task.sleep(nanoseconds: 250_000_000)
                        Paster.pressReturn()
                    }
                } else {
                    // macOS blocks the simulated paste without Accessibility access.
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    pill.show(.message("Copied · no paste access"), hideAfter: 3)
                }
            } catch {
                pill.show(.message("Transcription failed"), hideAfter: 2)
            }
        }
    }

    /// The send button: press Return in the front app. If dictation is still being recorded or
    /// transcribed, finish that first and send once the text has landed.
    private func send() {
        Paster.log("orange: send (recording \(state.recording), transcribing \(transcribing))")
        guard AXIsProcessTrusted() else {
            pill.show(.message("No access to send"), hideAfter: 2)
            return
        }
        if state.recording {
            sendAfterPaste = true
            stop()
        } else if transcribing {
            sendAfterPaste = true
        } else {
            Paster.pressReturn()
        }
    }

    /// The white button: clear the line being typed. Terminals do not act on Command-Delete unless
    /// they have been set up to, so there it is Control-U, the terminal's own "clear line";
    /// everywhere else it is Command-Delete.
    private func clearLine() {
        Paster.log("white: clear line")
        guard AXIsProcessTrusted() else { return }
        let terminals = ["com.googlecode.iterm2", "com.apple.Terminal", "dev.warp.Warp-Stable", "com.mitchellh.ghostty"]
        if terminals.contains(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "") {
            Paster.press(32, modifier: .control)
        } else {
            Paster.press(51, modifier: .command)
        }
    }

    /// The grey button: step to the next pane in iTerm (Command-]), so parallel sessions can be
    /// walked through without the mouse. From any other app it brings iTerm to the front.
    private func nextPane() {
        Paster.log("grey: next pane")
        let iterm = "com.googlecode.iterm2"
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == iterm {
            guard AXIsProcessTrusted() else { return }
            Paster.press(30, modifier: .command)
        } else {
            NSRunningApplication.runningApplications(withBundleIdentifier: iterm).first?.activate()
        }
    }

    private func cancel() {
        guard state.recording else { return }
        recorder.stop()
        state.recording = false
        statusItem.button?.image = NSImage(systemSymbolName: "asterisk", accessibilityDescription: "Streamline")
        pill.show(.message("Cancelled"), hideAfter: 0.9)
    }

    // MARK: Menus and window

    private func buildMenus() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "asterisk", accessibilityDescription: "Streamline")
        let menu = NSMenu()
        menu.addItem(withTitle: "Open Dashboard", action: #selector(showDashboard), keyEquivalent: "d").target = self
        let item = menu.addItem(withTitle: "Push-to-Talk for Skydive", action: #selector(toggleGate), keyEquivalent: "")
        item.target = self
        item.state = gate.enabled ? .on : .off
        gateItem = item
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Streamline", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu

        // A menu-bar app still needs an Edit menu for copy and paste to work in its text fields.
        let main = NSMenu()
        let appItem = NSMenuItem()
        appItem.submenu = NSMenu()
        appItem.submenu?.addItem(withTitle: "Quit Streamline", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(appItem)
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    @objc func showDashboard() {
        if window == nil {
            let w = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 860, height: 800),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered, defer: false)
            w.title = "Streamline"
            w.titleVisibility = .hidden
            w.titlebarAppearsTransparent = true
            w.isReleasedWhenClosed = false
            w.backgroundColor = NSColor(Theme.bg)
            w.contentView = NSHostingView(rootView: DashboardView(store: store, state: state))
            w.center()
            window = w
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showDashboard()
        return true
    }
}
