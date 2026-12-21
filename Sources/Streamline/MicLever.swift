import Foundation

/// A teenage engineering EP-2350 FX Mic used as a push-to-talk controller.
///
/// The mic's own firmware offers a Python prompt on a USB serial port. Asking it for the state of
/// its switches a few dozen times a second is enough to use the lever as a talk key and a button
/// as "send": nothing is written to the mic and its effects and samples are untouched.
///
/// The mic does not send audio over USB (only from its 3.5 mm jack), so recording still uses the
/// Mac's selected input.
final class MicLever {
    /// Lever squeezed / released, and the send (orange) button pressed. Called on the main queue.
    var onDown: () -> Void = {}
    var onUp: () -> Void = {}
    var onSend: () -> Void = {}
    /// The grey button: move to the next terminal pane.
    var onNext: () -> Void = {}
    /// The white button: clear the line being typed.
    var onClear: () -> Void = {}
    var onConnection: (Bool) -> Void = { _ in }

    // Switch numbers as the firmware reports them (ui.sw(n)): 4 is the lever, 2 the orange button
    // (1 is the white one, 0 the grey one).
    private let leverSwitch = 4
    private let sendSwitch = 2
    private let nextSwitch = 0
    private let clearSwitch = 1
    /// On the mic the orange button steps through its voice effects. Set this to have the mic
    /// ignore the button while it is used for sending.
    private let muteSendButtonOnMic = false
    private let pollInterval: TimeInterval = 0.03
    /// The lever switch can flicker near its threshold: only a release that lasts this long counts.
    private let releaseHold: TimeInterval = 0.18

    private let queue = DispatchQueue(label: "streamline.miclever")
    private var running = false

    func start() {
        guard !running else { return }
        running = true
        queue.async { [weak self] in self?.loop() }
    }

    private func loop() {
        while running {
            if let path = Self.findPort(), let fd = Self.open(path) {
                DispatchQueue.main.async { self.onConnection(true) }
                watch(fd)
                close(fd)
                DispatchQueue.main.async {
                    self.onConnection(false)
                    self.onUp()  // never leave a recording open if the mic is unplugged mid-sentence
                }
            }
            Thread.sleep(forTimeInterval: 2)
        }
    }

    /// The mic shows up as /dev/cu.usbmodemEP… (its serial number starts with EP).
    private static func findPort() -> String? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? []
        return names.first { $0.hasPrefix("cu.usbmodemEP") }.map { "/dev/" + $0 }
    }

    private static func open(_ path: String) -> Int32? {
        let fd = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        var t = termios()
        guard tcgetattr(fd, &t) == 0 else { close(fd); return nil }
        cfmakeraw(&t)
        t.c_cflag |= tcflag_t(CLOCAL | CREAD)
        cfsetspeed(&t, speed_t(B115200))
        guard tcsetattr(fd, TCSANOW, &t) == 0 else { close(fd); return nil }
        return fd
    }

    private func watch(_ fd: Int32) {
        // Ctrl-C clears anything half-typed at the prompt before the first question.
        let query = Array("print('ST',ui.sw(\(leverSwitch)),ui.sw(\(sendSwitch)),ui.sw(\(nextSwitch)),ui.sw(\(clearSwitch)))\r\n".utf8)
        var hello: [UInt8] = [3, 13, 10]
        _ = write(fd, &hello, hello.count)
        // Optionally have the mic ignore the send button. This lives in the mic's memory only:
        // unplugging it or switching it off brings the normal behaviour back.
        let quiet = #"exec("def _sl(m):\n    if (m>>16) in (1,2) and (m&0xFFFF)==\#(sendSwitch): return\n    python_callback(m)\n")"# + "\r\nui.callback(_sl)\r\n"
        if muteSendButtonOnMic {
            var setup = Array(quiet.utf8)
            Thread.sleep(forTimeInterval: 0.1)
            _ = write(fd, &setup, setup.count)
            Thread.sleep(forTimeInterval: 0.2)
        }

        var pending = ""
        var leverDown = false
        var releasedAt: TimeInterval?
        var sendDown = false
        var nextDown = false
        var clearDown = false
        var lastAnswer = Date().timeIntervalSinceReferenceDate
        var buffer = [UInt8](repeating: 0, count: 2048)

        while running {
            var q = query
            if write(fd, &q, q.count) < 0, errno != EAGAIN { return }  // unplugged
            Thread.sleep(forTimeInterval: pollInterval)

            let n = read(fd, &buffer, buffer.count)
            if n < 0, errno != EAGAIN { return }
            let now = Date().timeIntervalSinceReferenceDate
            if n > 0 { pending += String(decoding: buffer[0..<n], as: UTF8.self) }

            var lines = pending.components(separatedBy: "\n")
            pending = lines.removeLast()
            if pending.count > 4000 { pending = "" }
            for line in lines {
                // The prompt echoes the question too; the answer is the line that is only "ST a b c d".
                let parts = line.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
                guard parts.count == 5, parts[0] == "ST", let lever = Int(parts[1]), let send = Int(parts[2]), let next = Int(parts[3]),
                    let clear = Int(parts[4])
                else { continue }
                lastAnswer = now

                if lever == 1 {
                    releasedAt = nil
                    if !leverDown {
                        leverDown = true
                        DispatchQueue.main.async { self.onDown() }
                    }
                } else if leverDown {
                    if releasedAt == nil { releasedAt = now }
                    if let since = releasedAt, now - since >= releaseHold {
                        leverDown = false
                        releasedAt = nil
                        DispatchQueue.main.async { self.onUp() }
                    }
                }

                // Buttons read 1 at rest and 0 while pressed.
                let pressed = send == 0
                if pressed, !sendDown { DispatchQueue.main.async { self.onSend() } }
                sendDown = pressed
                let nextPressed = next == 0
                if nextPressed, !nextDown { DispatchQueue.main.async { self.onNext() } }
                nextDown = nextPressed
                let clearPressed = clear == 0
                if clearPressed, !clearDown { DispatchQueue.main.async { self.onClear() } }
                clearDown = clearPressed
            }
            // No answers for a while: the port is gone or the prompt is stuck. Reopen it.
            if now - lastAnswer > 3 { return }
        }
    }
}
