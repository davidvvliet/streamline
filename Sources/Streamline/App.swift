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
                Mono(text, size: 8.5, color: Theme.muted)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 20)
        .background(Theme.bg)
        .overlay(Rectangle().stroke(Theme.ink.opacity(0.55), lineWidth: 1))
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
        if let frame = screen?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: frame.midX - 90, y: frame.maxY - 26 - 4))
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
    private let pill = Pill()
    private var statusItem: NSStatusItem!
    private var window: NSWindow?
    private var startedAt = Date()
    private var targetApp = ""
    private var permissionTimer: Timer?
    private var triggerItems: [NSMenuItem] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let saved = UserDefaults.standard.string(forKey: "trigger"), let t = Hotkey.Trigger(rawValue: saved) {
            state.trigger = t
        }
        buildMenus()

        hotkey.trigger = state.trigger
        hotkey.isRecording = { [weak self] in self?.state.recording ?? false }
        hotkey.onStart = { [weak self] in self?.start() }
        hotkey.onStop = { [weak self] in self?.stop() }
        hotkey.onCancel = { [weak self] in self?.cancel() }
        hotkey.install()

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

    private func checkPermissions() {
        let trusted = AXIsProcessTrusted()
        if trusted, !state.accessibility { hotkey.install() }  // monitors only deliver once trusted
        state.accessibility = trusted
        state.microphone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    // MARK: Dictation

    private func start() {
        guard !state.recording else { return }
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
        statusItem.button?.image = NSImage(systemSymbolName: "waveform.circle.fill", accessibilityDescription: "Streamline")
    }

    private func stop() {
        guard state.recording else { return }
        let samples = recorder.stop()
        state.recording = false
        statusItem.button?.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Streamline")
        let duration = Double(samples.count) / 16_000
        guard duration > 0.3 else { pill.hide(); return }
        pill.show(.transcribing)
        let replacements = store.replacements.map { (spoken: $0.spoken, written: $0.written) }
        let app = targetApp
        Task {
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

    private func cancel() {
        guard state.recording else { return }
        recorder.stop()
        state.recording = false
        statusItem.button?.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Streamline")
        pill.show(.message("Cancelled"), hideAfter: 0.9)
    }

    // MARK: Menus and window

    private func buildMenus() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Streamline")
        let menu = NSMenu()
        menu.addItem(withTitle: "Open Dashboard", action: #selector(showDashboard), keyEquivalent: "d").target = self
        menu.addItem(.separator())
        let chord = menu.addItem(withTitle: "Trigger: Control + Option", action: #selector(useChord), keyEquivalent: "")
        chord.target = self
        chord.state = state.trigger == .controlOption ? .on : .off
        let fn = menu.addItem(withTitle: "Trigger: fn twice", action: #selector(useFn), keyEquivalent: "")
        fn.target = self
        fn.state = state.trigger == .doubleFn ? .on : .off
        triggerItems = [chord, fn]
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

    @objc private func useChord() { setTrigger(.controlOption) }
    @objc private func useFn() { setTrigger(.doubleFn) }

    private func setTrigger(_ trigger: Hotkey.Trigger) {
        state.trigger = trigger
        hotkey.trigger = trigger
        UserDefaults.standard.set(trigger.rawValue, forKey: "trigger")
        triggerItems.first?.state = trigger == .controlOption ? .on : .off
        triggerItems.last?.state = trigger == .doubleFn ? .on : .off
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
