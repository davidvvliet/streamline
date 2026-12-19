import SwiftUI

enum Theme {
    static let bg = Color(red: 0.055, green: 0.058, blue: 0.055)
    static let panel = Color(red: 0.075, green: 0.078, blue: 0.075)
    static let line = Color(red: 0.17, green: 0.175, blue: 0.17)
    static let grid = Color(red: 0.115, green: 0.12, blue: 0.115)
    static let ink = Color(red: 0.84, green: 0.84, blue: 0.82)
    static let muted = Color(red: 0.42, green: 0.425, blue: 0.41)
    static let green = Color(red: 0.44, green: 0.75, blue: 0.46)
    static let greenFill = Color(red: 0.16, green: 0.34, blue: 0.18)
}

struct Mono: View {
    let text: String
    var size: CGFloat = 11
    var color: Color = Theme.ink
    init(_ text: String, size: CGFloat = 11, color: Color = Theme.ink) {
        self.text = text
        self.size = size
        self.color = color
    }
    var body: some View {
        Text(text.uppercased())
            .font(.system(size: size, weight: .regular, design: .monospaced))
            .tracking(size * 0.14)
            .foregroundStyle(color)
    }
}

@MainActor
final class AppState: ObservableObject {
    enum Model: Equatable { case loading, ready, failed(String) }
    @Published var model: Model = .loading
    @Published var accessibility = false
    @Published var microphone = false
    @Published var recording = false
    let triggerLabel = "fn"
}

struct DashboardView: View {
    @ObservedObject var store: Store
    @ObservedObject var state: AppState
    var scrolls = true
    @State private var tab = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            hero
            stats
            tabs
            Rectangle().fill(Theme.line).frame(height: 1)
            if tab == 0 { HistoryList(store: store, triggerLabel: state.triggerLabel, scrolls: scrolls) } else { DictionaryList(store: store) }
        }
        .frame(minWidth: 780, minHeight: 760)
        .background(Theme.bg)
        .preferredColorScheme(.dark)
    }

    private var header: some View {
        HStack(spacing: 14) {
            Mono("Streamline", size: 13)
            Spacer()
            if !state.microphone {
                permission("Microphone access needed", pane: "Privacy_Microphone")
            }
            HStack(spacing: 7) {
                Circle().fill(state.model == .ready ? Theme.green : Theme.muted).frame(width: 6, height: 6)
                Mono(modelLabel, color: Theme.ink)
            }
        }
        .padding(.horizontal, 28)
        .padding(.top, 34)
        .padding(.bottom, 18)
    }

    private var modelLabel: String {
        switch state.model {
        case .loading: return "Loading model"
        case .ready: return state.recording ? "Listening" : "Ready · \(state.triggerLabel)"
        case .failed(let message): return "Model failed · \(message)"
        }
    }

    private func permission(_ label: String, pane: String) -> some View {
        Button {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
        } label: {
            HStack(spacing: 7) {
                Circle().stroke(Theme.ink, lineWidth: 1).frame(width: 6, height: 6)
                Mono(label).underline()
            }
        }
        .buttonStyle(.plain)
    }

    private var hero: some View {
        let days = store.wordsPerDay(14)
        return ZStack(alignment: .bottomLeading) {
            IsoChart(values: days)
            VStack(alignment: .leading, spacing: 8) {
                Mono("Words per day", size: 12)
                Mono("Last 14 days · today \(days.last ?? 0)", size: 12, color: Theme.muted)
            }
            .padding(24)
        }
        .frame(height: 320)
        .background(Theme.panel)
        .clipped()
        .overlay(Rectangle().stroke(Theme.line, lineWidth: 1))
        .padding(.horizontal, 28)
    }

    private var stats: some View {
        HStack(spacing: 0) {
            stat("Total words", store.totalWords.formatted())
            divider
            stat("Average WPM", store.averageWPM.formatted())
            divider
            stat("Dictations", store.dictations.count.formatted())
            divider
            stat("Day streak", store.streak.formatted())
        }
        .overlay(Rectangle().stroke(Theme.line, lineWidth: 1))
        .padding(.horizontal, 28)
        .padding(.top, 14)
    }

    private var divider: some View { Rectangle().fill(Theme.line).frame(width: 1, height: 84) }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(value)
                .font(.system(size: 28, weight: .light, design: .monospaced))
                .foregroundStyle(Theme.ink)
            Mono(label, size: 10, color: Theme.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18)
    }

    private var tabs: some View {
        HStack(spacing: 24) {
            tabButton("History", 0)
            tabButton("Dictionary", 1)
            Spacer()
        }
        .padding(.horizontal, 28)
        .padding(.top, 26)
        .padding(.bottom, 12)
    }

    private func tabButton(_ label: String, _ index: Int) -> some View {
        Button { tab = index } label: {
            Mono(label, color: tab == index ? Theme.ink : Theme.muted)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - History

struct HistoryList: View {
    @ObservedObject var store: Store
    var triggerLabel = "fn"
    var scrolls = true
    @State private var copied: Int64?

    private static let time: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "dd MMM HH:mm"
        return f
    }()

    var body: some View {
        if store.dictations.isEmpty {
            VStack {
                Spacer()
                Mono("Nothing yet · press \(triggerLabel) and speak", color: Theme.muted)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else {
            if scrolls {
                ScrollView {
                    LazyVStack(spacing: 0) { rows(300) }
                }
            } else {
                // Static layout for image rendering, which cannot draw scroll views.
                VStack(spacing: 0) {
                    rows(5)
                    Spacer(minLength: 0)
                }
            }
        }
    }

    @ViewBuilder
    private func rows(_ limit: Int) -> some View {
        ForEach(store.dictations.prefix(limit)) { d in
            row(d)
            Rectangle().fill(Theme.line.opacity(0.6)).frame(height: 1)
        }
    }

    private func row(_ d: Dictation) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 18) {
            Mono(Self.time.string(from: d.date), size: 10, color: Theme.muted)
                .frame(width: 104, alignment: .leading)
            Text(d.text)
                .font(.system(size: 12.5))
                .foregroundStyle(Theme.ink)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
            Mono(copied == d.id ? "Copied" : "\(d.words) w · \(d.wpm) wpm", size: 10,
                 color: copied == d.id ? Theme.green : Theme.muted)
                .frame(width: 128, alignment: .trailing)
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 11)
        .contentShape(Rectangle())
        .onTapGesture {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(d.text, forType: .string)
            copied = d.id
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { if copied == d.id { copied = nil } }
        }
        .contextMenu {
            Button("Delete") { store.delete(d) }
        }
        .help("Click to copy")
    }
}

// MARK: - Dictionary

struct DictionaryList: View {
    @ObservedObject var store: Store
    @State private var spoken = ""
    @State private var written = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                field("When I say", text: $spoken)
                Mono("→", color: Theme.muted)
                field("Write", text: $written)
                Button(action: add) { Mono("Add", color: canAdd ? Theme.green : Theme.muted) }
                    .buttonStyle(.plain)
                    .disabled(!canAdd)
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 12)
            Rectangle().fill(Theme.line.opacity(0.6)).frame(height: 1)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(store.replacements) { r in
                        HStack(spacing: 12) {
                            Text(r.spoken).frame(maxWidth: .infinity, alignment: .leading)
                            Mono("→", color: Theme.muted)
                            Text(r.written).frame(maxWidth: .infinity, alignment: .leading)
                            Button { store.delete(r) } label: { Mono("Remove", size: 10, color: Theme.muted) }
                                .buttonStyle(.plain)
                        }
                        .font(.system(size: 12.5))
                        .foregroundStyle(Theme.ink)
                        .padding(.horizontal, 28)
                        .padding(.vertical, 11)
                        Rectangle().fill(Theme.line.opacity(0.6)).frame(height: 1)
                    }
                }
            }
        }
    }

    private var canAdd: Bool {
        !spoken.trimmingCharacters(in: .whitespaces).isEmpty && !written.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func add() {
        guard canAdd else { return }
        store.addReplacement(
            spoken: spoken.trimmingCharacters(in: .whitespaces), written: written.trimmingCharacters(in: .whitespaces))
        spoken = ""
        written = ""
    }

    private func field(_ placeholder: String, text: Binding<String>) -> some View {
        TextField(placeholder, text: text)
            .textFieldStyle(.plain)
            .font(.system(size: 12.5))
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .overlay(Rectangle().stroke(Theme.line, lineWidth: 1))
            .onSubmit(add)
    }
}

// MARK: - Isometric bar chart

struct IsoChart: View {
    let values: [Int]  // oldest first, today last

    var body: some View {
        Canvas { ctx, size in
            let c = CGFloat(cos(Double.pi / 6))
            let s: CGFloat = 0.5
            let n = CGFloat(max(values.count, 1))
            let maxH: CGFloat = 3.4
            let pad: CGFloat = 0.9
            let (x0, x1, y0, y1) = (-pad, n + pad, -pad, 1 + pad)

            // Fit the scene into the canvas.
            let minX = (x0 - y1) * c, maxX = (x1 - y0) * c
            let minY = (x0 + y0) * s - maxH, maxY = (x1 + y1) * s + 0.3
            let unit = min(size.width * 0.7 / (maxX - minX), size.height * 0.9 / (maxY - minY))
            let ox = size.width / 2 - (minX + maxX) / 2 * unit
            let oy = size.height / 2 - (minY + maxY) / 2 * unit
            func p(_ x: CGFloat, _ y: CGFloat, _ z: CGFloat) -> CGPoint {
                CGPoint(x: ox + (x - y) * c * unit, y: oy + ((x + y) * s - z) * unit)
            }

            // Ground grid.
            var grid = Path()
            for k in stride(from: -80, through: 80, by: 2) {
                let k = CGFloat(k)
                grid.move(to: p(-200, k, 0)); grid.addLine(to: p(200, k, 0))
                grid.move(to: p(k, -200, 0)); grid.addLine(to: p(k, 200, 0))
            }
            ctx.stroke(grid, with: .color(Theme.grid), lineWidth: 0.6)

            func face(_ pts: [CGPoint], fill: Color, stroke: Color) {
                var path = Path()
                path.addLines(pts)
                path.closeSubpath()
                ctx.fill(path, with: .color(fill))
                ctx.stroke(path, with: .color(stroke), style: StrokeStyle(lineWidth: 0.9, lineJoin: .round))
            }
            func box(_ ax: CGFloat, _ bx: CGFloat, _ ay: CGFloat, _ by: CGFloat, _ az: CGFloat, _ bz: CGFloat,
                     top: Color, left: Color, right: Color, stroke: Color) {
                face([p(ax, by, az), p(bx, by, az), p(bx, by, bz), p(ax, by, bz)], fill: left, stroke: stroke)
                face([p(bx, ay, az), p(bx, by, az), p(bx, by, bz), p(bx, ay, bz)], fill: right, stroke: stroke)
                face([p(ax, ay, bz), p(bx, ay, bz), p(bx, by, bz), p(ax, by, bz)], fill: top, stroke: stroke)
            }

            let outline = Color(white: 0.60)
            // Platform.
            box(x0, x1, y0, y1, -0.22, 0,
                top: Color(white: 0.125), left: Color(white: 0.10), right: Color(white: 0.08), stroke: outline)

            // Bars, far to near.
            let peak = CGFloat(max(values.max() ?? 0, 1))
            for (i, v) in values.enumerated() {
                let h = max(0.07, CGFloat(v) / peak * maxH)
                let x = CGFloat(i)
                if i == values.count - 1 {
                    box(x + 0.2, x + 0.8, 0.2, 0.8, 0, h,
                        top: Color(red: 0.21, green: 0.44, blue: 0.23), left: Theme.greenFill,
                        right: Color(red: 0.12, green: 0.26, blue: 0.14),
                        stroke: Theme.green)
                } else {
                    box(x + 0.2, x + 0.8, 0.2, 0.8, 0, h,
                        top: Color(white: 0.21), left: Color(white: 0.165), right: Color(white: 0.125), stroke: outline)
                }
            }
        }
    }
}
