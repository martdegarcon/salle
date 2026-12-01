import AppKit
import AVFoundation
import SwiftUI

@MainActor
final class CallState: ObservableObject {
    enum Mode: Equatable { case idle, loading, live, demo }
    @Published var mode: Mode = .idle
    @Published var product = UserDefaults.standard.string(forKey: "product") ?? ""
    @Published var cue: Cue?
    @Published var communicationStyle: String?
    @Published var turns: [Turn] = []
    @Published var mic: Float = 0
    @Published var system: Float = 0
    @Published var issue: String?
    @Published private(set) var speechIssue: String?
    @Published private(set) var captureIssue: String?
    @Published var savingContext = false
    @Published var showTranscript = false
    @Published var pinned = true
    private var pipeline: Pipeline?
    private var capture: AudioCapture?
    private var session = UUID()
    private var isDemo = false
    private var demoTask: Task<Void, Never>?
    private var captureMonitor: Task<Void, Never>?
    private var routeChangeTask: Task<Void, Never>?
    private var lastSystemPacket: TimeInterval?
    private var captureStartedAt: TimeInterval = 0
    private var recoveredFromStall = false

    func start(demo: Bool) {
        guard mode == .idle else { return }
        let id = UUID()
        session = id
        mode = .loading
        isDemo = demo
        turns = []
        cue = nil
        communicationStyle = nil
        mic = 0
        system = 0
        issue = nil
        speechIssue = nil
        captureIssue = nil
        let brief = demo ? "Система отчётности для отдела продаж. Можно показать рабочий процесс на тестовых данных. Условия миграции уточняются на пилоте." : product
        let pipeline = Pipeline(product: brief) { [weak self] update in
            Task { @MainActor in
                guard let self, self.session == id else { return }
                self.apply(update)
            }
        }
        self.pipeline = pipeline
        pipeline.prepare()
    }

    private func apply(_ update: Update) {
        switch update {
        case .ready:
            if isDemo { playDemo() } else { startCapture() }
        case .level(let side, let level):
            if side == .mine { mic = level }
            else {
                system = level
                if mode == .live {
                    lastSystemPacket = ProcessInfo.processInfo.systemUptime
                    recoveredFromStall = false
                    if captureIssue != nil { captureIssue = nil }
                }
            }
        case .turn(let turn):
            turns.append(turn)
            if turns.count > 30 { turns.removeFirst() }
        case .cue(let cue, let style):
            self.cue = cue
            self.communicationStyle = style
        case .speechStatus(let message):
            if speechIssue != message { speechIssue = message }
        case .issue(let message):
            if mode == .loading { stop() }
            issue = message
        }
    }

    private func startCapture() {
        let id = session
        Task {
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                guard id == session else { return }
                stop()
                issue = "Разрешите микрофон для «Реплики» в настройках macOS, затем запустите звонок ещё раз."
                return
            }
            guard id == session else { return }
            do {
                try connectCapture()
                mode = .live
                monitorCapture()
            } catch {
                stop()
                issue = error.localizedDescription
            }
        }
    }

    private func connectCapture() throws {
        guard let pipeline else { return }
        capture?.stop()
        capture = nil
        lastSystemPacket = nil
        captureStartedAt = ProcessInfo.processInfo.systemUptime
        mic = 0
        system = 0
        let next = AudioCapture()
        try next.start { [weak pipeline] side, samples in pipeline?.accept(side, samples) }
        let id = session
        next.observeRouteChanges { [weak self] in
            Task { @MainActor in
                guard let self, self.session == id, self.mode == .live else { return }
                self.routeChangeTask?.cancel()
                self.routeChangeTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(400))
                    guard !Task.isCancelled, self.session == id else { return }
                    self.reconnectCapture()
                }
            }
        }
        capture = next
    }

    func reconnectCapture() {
        guard mode == .live else { return }
        recoveredFromStall = true
        do {
            try connectCapture()
            captureIssue = nil
        } catch {
            captureIssue = error.localizedDescription
        }
    }

    private func monitorCapture() {
        let id = session
        captureMonitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self, self.session == id else { return }
                let now = ProcessInfo.processInfo.systemUptime
                let silentFor = now - (self.lastSystemPacket ?? self.captureStartedAt)
                if silentFor > (self.lastSystemPacket == nil ? 8 : 6), !self.recoveredFromStall {
                    self.reconnectCapture()
                } else if self.lastSystemPacket == nil, silentFor > 12,
                          self.captureIssue == nil {
                    self.captureIssue = "Жду системный звук. Если собеседник говорит, переподключи звук в меню «Звонок»."
                }
            }
        }
    }

    private func playDemo() {
        do {
            let clips = try DemoClip.load()
            let id = session
            mode = .demo
            demoTask = Task {
                for clip in clips {
                    let samples = clip.samples + Array(repeating: Float.zero, count: 8_000)
                    for offset in stride(from: 0, to: samples.count, by: 800) {
                        guard !Task.isCancelled, session == id else { return }
                        pipeline?.accept(clip.side, Array(samples[offset..<min(offset + 800, samples.count)]), suppressEcho: false)
                        try? await Task.sleep(for: .milliseconds(38))
                    }
                }
                guard session == id else { return }
                mic = 0
                system = 0
            }
        } catch {
            stop()
            issue = error.localizedDescription
        }
    }

    func stop() {
        session = UUID()
        demoTask?.cancel()
        demoTask = nil
        captureMonitor?.cancel()
        captureMonitor = nil
        routeChangeTask?.cancel()
        routeChangeTask = nil
        captureIssue = nil
        speechIssue = nil
        recoveredFromStall = false
        capture?.stop()
        capture = nil
        pipeline?.stop()
        pipeline = nil
        mode = .idle
        cue = nil
        communicationStyle = nil
        mic = 0
        system = 0
    }

    func saveProduct(_ value: String) {
        product = String(value.prefix(700))
        UserDefaults.standard.set(product, forKey: "product")
        savingContext = false
    }
}

struct ContextView: View {
    @ObservedObject var state: CallState
    @State var draft: String

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("Описание продукта").font(.system(size: 21, weight: .semibold))
            Text("Укажите, что вы продаёте, какие условия можете подтвердить и какой следующий шаг готовы предложить.")
                .font(.system(size: 13)).foregroundStyle(muted)
            TextEditor(text: $draft)
                .font(.system(size: 14))
                .scrollContentBackground(.hidden)
                .padding(7)
                .frame(height: 125)
                .background(tile, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityLabel("Что вы продаёте")
                .onChange(of: draft) { _, value in if value.count > 700 { draft = String(value.prefix(700)) } }
            HStack {
                Text("\(draft.count)/700").font(.system(size: 11)).foregroundStyle(muted)
                Spacer()
                Button("Отмена") { state.savingContext = false }.keyboardShortcut(.cancelAction)
                Button("Сохранить") { state.saveProduct(draft) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 460)
        .background(surface)
        .foregroundStyle(textInk)
        .tint(lime)
    }
}

@main
enum Boot {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--test-worker" {
            exit(WorkerFixture.run(CommandLine.arguments[2]))
        }
        if CommandLine.arguments.contains("--unit-test") { exit(SelfTest.runUnit()) }
        if CommandLine.arguments.contains("--self-test") { exit(SelfTest.run()) }
        if CommandLine.arguments.contains("--ui-probe") { UIProbe.run(); return }
        if CommandLine.arguments.contains("--audio-probe") { AudioProbe.run(); return }
        CallCueApp.main()
    }

}

struct CallCueApp: App {
    @StateObject private var state = CallState()

    var body: some Scene {
        Window("Реплика", id: "callcue") { CallView(state: state) }
            .windowStyle(.hiddenTitleBar)
            .defaultSize(width: 406, height: 276)
            .windowResizability(.contentSize)
            .defaultPosition(.topTrailing)
            .commands {
                CommandMenu("Звонок") {
                    Button(state.mode == .idle ? "Начать звонок" : "Остановить") {
                        if state.mode == .idle { state.start(demo: false) } else { state.stop() }
                    }
                    .keyboardShortcut(.return, modifiers: [.command])
                    Button("Переподключить звук") { state.reconnectCapture() }
                        .disabled(state.mode != .live)
                    Button("Демо") { state.start(demo: true) }
                        .disabled(state.mode != .idle)
                    Divider()
                    Button("Описание продукта…") { state.savingContext = true }
                        .disabled(state.mode != .idle)
                    Button("Расшифровка…") { state.showTranscript = true }
                        .disabled(state.turns.isEmpty)
                    Toggle("Поверх окон", isOn: $state.pinned)
                }
            }
    }
}
