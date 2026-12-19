import AppKit
import SwiftUI

let arguments = CommandLine.arguments

if let i = arguments.firstIndex(of: "--transcribe"), i + 1 < arguments.count {
    // Self-test: transcribe an audio file and print the result with timings.
    let url = URL(fileURLWithPath: arguments[i + 1])
    Task {
        do {
            let transcriber = Transcriber()
            var t = Date()
            try await transcriber.load()
            print(String(format: "model load: %.2fs", Date().timeIntervalSince(t)))
            for run in 1...2 {
                t = Date()
                let raw = try await transcriber.transcribe(file: url)
                print(String(format: "run %d: %.3fs", run, Date().timeIntervalSince(t)))
                if run == 2 {
                    print("raw:     \(raw)")
                    print("cleaned: \(Cleaner.clean(raw, replacements: []))")
                }
            }
            exit(0)
        } catch {
            print("error: \(error)")
            exit(1)
        }
    }
    dispatchMain()
} else if let i = arguments.firstIndex(of: "--snapshot"), i + 1 < arguments.count {
    // Render the dashboard with sample data to a PNG, for checking the design.
    MainActor.assumeIsolated {
        let store = Store(path: ":memory:")
        let samples = [
            "Let's move the review to Thursday afternoon so everyone has time to read the draft first.",
            "Can you check whether the training run finished overnight and send me the reward curve?",
            "Thanks for the quick turnaround. I'll look at the numbers tonight and reply tomorrow morning.",
            "Add a note that the dashboard should stay simple, with only the four stats at the top.",
            "Sounds good, see you at ten.",
            "The second paragraph is too long. Split it after the sentence about latency, and cut the part where we repeat the benchmark numbers, since the table already covers them.",
            "Remind me to renew the domain before the end of the month.",
        ]
        let perDay = [3, 5, 2, 0, 6, 8, 4, 7, 1, 5, 9, 6, 4, 7]
        for (offset, count) in perDay.enumerated() {
            let day = Calendar.current.date(byAdding: .day, value: offset - (perDay.count - 1), to: Date())!
            for k in 0..<count {
                let text = samples[(k * 3 + offset) % samples.count]
                let words = Double(Cleaner.wordCount(text))
                store.add(text: text, duration: words / (2.2 + Double(k % 3) * 0.2),
                          app: "Notes", date: day.addingTimeInterval(Double(-k * 900)))
            }
        }
        let state = AppState()
        state.model = .ready
        state.accessibility = true
        state.microphone = true
        let view = DashboardView(store: store, state: state, scrolls: false).frame(width: 860, height: 800)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        if let image = renderer.nsImage, let tiff = image.tiffRepresentation,
           let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: arguments[i + 1]))
            print("wrote \(arguments[i + 1])")
        } else {
            print("render failed")
        }
    }
    exit(0)
} else {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
