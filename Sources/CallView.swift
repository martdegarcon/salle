import AppKit
import SwiftUI

let surface = Color(red: 0.072, green: 0.080, blue: 0.078)
let tile = Color(red: 0.123, green: 0.141, blue: 0.132)
let textInk = Color(red: 0.95, green: 0.97, blue: 0.95)
let muted = Color(red: 0.66, green: 0.72, blue: 0.68)
let lime = Color(red: 0.66, green: 0.96, blue: 0.43)
private let heroInk = Color(red: 0.043, green: 0.108, blue: 0.054)

struct CallView: View {
    @ObservedObject var state: CallState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if state.mode == .idle {
                Button { state.start(demo: false) } label: { actionCard }
                    .buttonStyle(.plain)
                    .help("Начать слушать звонок")
            } else {
                actionCard
            }
            if let cue = state.cue { contextRow(cue) }
            if let issue = state.issue ?? state.captureIssue ?? state.speechIssue {
                Label(issue, systemImage: "exclamationmark.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(Color(red: 1, green: 0.76, blue: 0.46))
                    .padding(.horizontal, 4)
                    .fixedSize(horizontal: false, vertical: true)
            }
            controls
        }
        .padding(10)
        .frame(width: 406)
        .foregroundStyle(textInk)
        .background(surface)
        .preferredColorScheme(.dark)
        .background(WindowBehavior(pinned: state.pinned))
        .onDisappear { state.stop() }
        .sheet(isPresented: $state.savingContext) { ContextView(state: state, draft: state.product) }
        .sheet(isPresented: $state.showTranscript) { transcript }
    }

    private var headline: String {
        if let cue = state.cue { return cue.line }
        switch state.mode {
        case .idle: return "Начать звонок"
        case .loading: return "Подключаюсь…"
        case .live, .demo: return "Слушаю"
        }
    }

    private var actionCard: some View {
        ZStack(alignment: .bottomLeading) {
            MotionField(active: state.mode == .live || state.mode == .demo)
                .accessibilityHidden(true)
            Text(headline)
                .font(.system(size: 43, weight: .bold))
                .tracking(-1.85)
                .lineSpacing(-1)
                .lineLimit(2)
                .minimumScaleFactor(0.64)
                .foregroundStyle(heroInk)
                .frame(width: 329, alignment: .leading)
                .padding(.leading, 22)
                .padding(.bottom, 20)
                .contentTransition(.opacity)
                .animation(.easeOut(duration: 0.18), value: headline)
                .accessibilityAddTraits(.isHeader)
        }
        .frame(height: 155)
        .clipShape(.rect(cornerRadius: 18))
    }

    private func contextRow(_ cue: Cue) -> some View {
        HStack(spacing: 8) {
            contextTile("Тип общения", value: state.communicationStyle ?? "Пока неясен")
            contextTile("Акцент", value: cue.topic, highlighted: true)
        }
    }

    private func contextTile(_ title: String, value: String, highlighted: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(muted)
            Text(value)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(highlighted ? lime : textInk)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
        .background(tile, in: .rect(cornerRadius: 11))
        .accessibilityElement(children: .combine)
    }

    private var controls: some View {
        HStack(spacing: 7) {
            if state.mode == .idle {
                Spacer()
                control("Демо", icon: "waveform") { state.start(demo: true) }
            } else {
                HStack(spacing: 10) {
                    if state.mode == .demo {
                        Text("Демо")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(muted)
                    } else {
                        channel("Микрофон", icon: "mic.fill", present: state.mic > 0.004)
                        channel("Звук собеседника", icon: "speaker.wave.2.fill", present: state.system > 0.004)
                    }
                }
                .padding(.leading, 6)
                Spacer()
                control("Стоп", icon: "stop.fill") { state.stop() }
            }
        }
        .frame(minHeight: 30)
    }

    private func control(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 11)
                .frame(height: 30)
                .foregroundStyle(textInk)
                .background(tile, in: .rect(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }

    private func channel(_ title: String, icon: String, present: Bool) -> some View {
        Image(systemName: icon)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(present ? lime : muted.opacity(0.60))
            .accessibilityLabel(present ? "\(title): есть сигнал" : "\(title): тишина")
            .help(title)
    }

    private var transcript: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Расшифровка").font(.system(size: 18, weight: .semibold))
                Spacer()
                Button("Готово") { state.showTranscript = false }.keyboardShortcut(.cancelAction)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 9) {
                    ForEach(state.turns) { turn in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(turn.side.rawValue).font(.system(size: 11, weight: .semibold)).foregroundStyle(lime)
                            Text(turn.text).font(.system(size: 13))
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
        }
        .padding(16)
        .frame(width: 406, height: 275)
        .background(surface)
    }
}

private struct MotionField: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let active: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: !active || reduceMotion)) { timeline in
            let time = active && !reduceMotion ? timeline.date.timeIntervalSinceReferenceDate : 0
            Canvas { context, size in
                let bounds = CGRect(origin: .zero, size: size)
                context.fill(Path(bounds), with: .linearGradient(
                    Gradient(colors: [Color(red: 0.82, green: 1, blue: 0.61), lime]),
                    startPoint: .zero, endPoint: CGPoint(x: size.width, y: size.height)
                ))
                let sway = CGFloat(sin(time * 0.72)) * 13
                let drift = CGFloat(cos(time * 0.54)) * 17
                context.drawLayer { layer in
                    layer.addFilter(.blur(radius: 17))
                    ribbon(in: &layer, size: size, drift: drift, lift: sway, width: 39,
                           color: Color(red: 0.18, green: 0.68, blue: 0.36).opacity(0.79))
                    ribbon(in: &layer, size: size, drift: drift + 49, lift: sway - 27, width: 20,
                           color: Color(red: 0.95, green: 1, blue: 0.71).opacity(0.88))
                    ribbon(in: &layer, size: size, drift: drift + 18, lift: sway + 28, width: 13,
                           color: Color(red: 0.25, green: 0.78, blue: 0.51).opacity(0.72))
                }
                context.fill(Path(bounds), with: .linearGradient(
                    Gradient(colors: [Color(red: 0.80, green: 0.98, blue: 0.56).opacity(0.84), .clear]),
                    startPoint: .zero, endPoint: CGPoint(x: size.width * 0.78, y: size.height * 0.40)
                ))
            }
        }
    }

    private func ribbon(in context: inout GraphicsContext, size: CGSize, drift: CGFloat, lift: CGFloat,
                        width: CGFloat, color: Color) {
        let path = Path { path in
            path.move(to: CGPoint(x: size.width * 0.39 + drift, y: size.height + 54 + lift))
            path.addCurve(to: CGPoint(x: size.width * 1.10 + drift, y: -38 + lift),
                          control1: CGPoint(x: size.width * 0.62 + drift, y: size.height * 0.74 + lift),
                          control2: CGPoint(x: size.width * 0.83 + drift, y: size.height * 0.05 + lift))
        }
        context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round))
    }
}

private struct WindowBehavior: NSViewRepresentable {
    let pinned: Bool

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.level = pinned ? .floating : .normal
            window.backgroundColor = NSColor(surface)
            window.sharingType = .none
            window.isMovableByWindowBackground = true
        }
    }
}
