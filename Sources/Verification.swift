import AppKit
import AVFoundation
import Foundation
import SwiftUI

enum SelfTest {
    static func runUnit() -> Int32 {
        do {
            try checkSalesPlaybook()
            try checkPipelineRecovery()
            try RegressionTests.run()
            return EXIT_SUCCESS
        } catch {
            fputs("\(error.localizedDescription)\n", stderr)
            return EXIT_FAILURE
        }
    }

    static func run() -> Int32 {
        guard runUnit() == EXIT_SUCCESS else { return EXIT_FAILURE }
        do {
            let clips = try DemoClip.load()
            let start = Date()
            let speech = try LocalWorker("transcribe", model: "ggml-small-q5_1.bin", requestTimeout: 40)
            let coach = try LocalWorker("coach", model: "qwen2.5-1.5b-instruct-q4_k_m.gguf", requestTimeout: 30)
            var dialogue = Conversation(product: "Сервис отчётности. Можно показать пример на тестовых данных.")
            print("Модели загружены за \(String(format: "%.2f", Date().timeIntervalSince(start))) с")
            for clip in clips {
                var segmenter = SpeechSegmenter()
                let frames = clip.samples + Array(repeating: Float.zero, count: 8_000)
                var combined: [String] = []
                for offset in stride(from: 0, to: frames.count, by: 800) {
                    let samples = Array(frames[offset..<min(offset + 800, frames.count)])
                    if let chunk = segmenter.accept(samples, level: amplitude(samples)) {
                        let start = Date()
                        let text: String
                        do {
                            text = try speech.transcribe(chunk)
                        } catch {
                            throw CallError("Whisper, \(clip.side.rawValue): \(error.localizedDescription)")
                        }
                        print("\(clip.side.rawValue) (\(String(format: "%.2f", Date().timeIntervalSince(start))) с): \(text)")
                        combined.append(text)
                    }
                }
                guard dialogue.add(side: clip.side, text: combined.joined(separator: " ")) else {
                    throw CallError("Тестовая реплика не распознана")
                }
                if clip.side == .customer {
                    if let priority = dialogue.takePriorityCue() {
                        print("Подсказка: \(priority.line) | \(priority.topic)")
                        continue
                    }
                    let start = Date()
                    let generated = try coach.generate(dialogue.prompt())
                    guard !generated.isEmpty else { throw CallError("Qwen вернула пустой результат") }
                    let cue = dialogue.cue(from: generated)
                    print("Qwen (\(String(format: "%.2f", Date().timeIntervalSince(start))) с): \(generated)")
                    print("Подсказка: \(cue.line) | \(cue.topic)")
                }
            }
            guard dialogue.repeated.contains("внедрение"), dialogue.repeatCount == 2,
                  dialogue.fallbackCue().line == "Зафиксируй, кто перенесёт данные" else { throw CallError("Повтор темы внедрения не обнаружен") }
            print("Повторяется: \(dialogue.repeated)")
            var close = Conversation(product: "")
            _ = close.add(side: .customer, text: "Мы пока не готовы начать.")
            guard close.takePriorityCue() == nil else { throw CallError("Преждевременный призыв к старту") }
            _ = close.add(side: .customer, text: "Да, мы готовы начать.")
            guard close.takePriorityCue()?.line == "Зафиксируй дату следующего шага" else {
                throw CallError("Готовность начать не распознана")
            }
            return EXIT_SUCCESS
        } catch {
            fputs("\(error.localizedDescription)\n", stderr)
            return EXIT_FAILURE
        }
    }

    private static func checkPipelineRecovery() throws {
        let ready = DispatchSemaphore(value: 0)
        let coachBusy = DispatchSemaphore(value: 0)
        let releaseCoach = DispatchSemaphore(value: 0)
        let freshCue = DispatchSemaphore(value: 0)
        let newStyle = DispatchSemaphore(value: 0)
        var speechStarts = 0
        var scripted = ["Сейчас сложно принять решение", "Цена слишком высокая", "Хочу понять, как это устроено"]
        let pipeline = Pipeline(product: "", loadWorker: { kind in
            switch kind {
            case .speech:
                speechStarts += 1
                if speechStarts == 1 {
                    return ScriptedWorker(recognize: { throw CallError("Тестовая остановка распознавания") })
                }
                return ScriptedWorker(recognize: { scripted.isEmpty ? "" : scripted.removeFirst() })
            case .coach:
                return ScriptedWorker(respond: {
                    coachBusy.signal()
                    _ = releaseCoach.wait(timeout: .now() + 4)
                    return "Согласуй переход на тариф"
                })
            }
        }) { update in
            switch update {
            case .ready: ready.signal()
            case .cue(let cue, _) where cue.topic == "Предел бюджета": freshCue.signal()
            case .cue(let cue, let style) where cue.topic == "Логика решения" && style == "Аналитический":
                newStyle.signal()
            default: break
            }
        }
        defer {
            pipeline.stop()
            releaseCoach.signal()
            releaseCoach.signal()
        }
        func speak() {
            for _ in 0..<12 { pipeline.accept(.customer, Array(repeating: 0.1, count: 800)) }
            for _ in 0..<10 { pipeline.accept(.customer, Array(repeating: 0, count: 800)) }
        }
        pipeline.prepare()
        guard ready.wait(timeout: .now() + 2) == .success else { throw CallError("Конвейер не запустился") }
        speak()
        guard coachBusy.wait(timeout: .now() + 2) == .success else {
            throw CallError("Распознавание не восстановилось после сбоя")
        }
        speak()
        guard freshCue.wait(timeout: .now() + 2) == .success else {
            throw CallError("Новая подсказка зависела от ответа занятой модели")
        }
        speak()
        guard newStyle.wait(timeout: .now() + 2) == .success else {
            throw CallError("Тип общения не обновился во время задержки модели")
        }
        print("Сбой распознавания и занятая модель: подсказки продолжаются.")
    }

    private static func checkSalesPlaybook() throws {
        let examples = [
            ("Мне важен измеримый результат и рост.", "Покажи результат в цифрах"),
            ("Для меня важна предсказуемость, нужен пошаговый план.", "Разложи процесс по шагам"),
            ("Нам важно выделиться в нише.", "Подсвети, чем они выделятся"),
            ("Хочу понять, как это устроено.", "Объясни, почему это работает"),
            ("Важно не подвести команду.", "Покажи, как поддержишь команду"),
            ("Да, наверное, можно попробовать.", "Уточни, остались ли сомнения")
        ]
        for (sentence, action) in examples {
            var conversation = Conversation(product: "")
            _ = conversation.add(side: .customer, text: sentence)
            guard conversation.takePriorityCue()?.line == action else {
                throw CallError("База подсказок: не сработал пример «\(sentence)».")
            }
        }
        var ambiguous = Conversation(product: "")
        _ = ambiguous.add(side: .mine, text: "Вам важна предсказуемость.")
        _ = ambiguous.add(side: .customer, text: "Интересно, давай ещё обсудим.")
        guard ambiguous.takePriorityCue() == nil else {
            throw CallError("Приоритет выведен из слов продавца или из слабого сигнала.")
        }
        _ = ambiguous.add(side: .customer, text: "Нужна логика и понятная механика.")
        _ = ambiguous.add(side: .customer, text: "Интересует, какой принцип выбран.")
        guard ambiguous.takePriorityCue()?.topic == "Логика решения" else {
            throw CallError("Повторяющийся приоритет пропущен.")
        }
        let styled = ambiguous.cue(from: "Объясни механику решения\nВажность: логика")
        guard styled.topic == "Логика решения" else { throw CallError("Служебное поле попало на карточку.") }
        print("База подсказок: пять приоритетов, неуверенное согласие и повтор проверены.")
    }
}

private struct ScriptedWorker: InferenceWorker {
    var recognize: () throws -> String = { "" }
    var respond: () throws -> String = { "" }

    func transcribe(_ samples: [Float]) throws -> String { try recognize() }
    func generate(_ prompt: String) throws -> String { try respond() }
}

enum AudioProbe {
    static func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                fputs("Микрофон: доступ не предоставлен\n", stderr)
                exit(2)
            }
            let probe = LiveProbe()
            await probe.run()
        }
        app.run()
    }
}

@MainActor
private final class LiveProbe {
    private var ready = false
    private var cues: [Cue] = []
    private var transcript: [String] = []

    func run() async {
        let meter = ProbeMeter()
        let pipeline = Pipeline(product: "Сервис отчётности. Можно показать процесс на тестовых данных.") { [weak self] update in
            Task { @MainActor in
                guard let self else { return }
                switch update {
                case .ready: self.ready = true
                case .turn(let turn) where turn.side == .customer: self.transcript.append(turn.text)
                case .cue(let cue, _): self.cues.append(cue)
                case .issue(let message): fputs("\(message)\n", stderr)
                default: break
                }
            }
        }
        let capture = AudioCapture()
        do {
            pipeline.prepare()
            for _ in 0..<120 {
                if ready { break }
                try await Task.sleep(for: .milliseconds(150))
            }
            guard ready else { throw CallError("Модели не готовы.") }
            try capture.start { side, samples in
                meter.record(side, samples)
                pipeline.accept(side, samples)
            }
            try await play(
                "Меня волнует внедрение. Кто будет переносить данные?",
                expecting: "Зафиксируй, кто перенесёт данные")
            try await play(
                "Для меня важна предсказуемость, нужен пошаговый план.",
                expecting: "Разложи процесс по шагам")
            capture.stop()
            pipeline.stop()
            let signals = meter.report()
            exit(signals ? 0 : 3)
        } catch {
            capture.stop()
            pipeline.stop()
            fputs("\(error.localizedDescription)\n", stderr)
            exit(2)
        }
    }
    private func play(_ phrase: String, expecting action: String) async throws {
        let startTranscript = transcript.count
        let startCues = cues.count
        let sound = Process()
        sound.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        sound.arguments = ["-v", "Milena", phrase]
        try sound.run()
        for _ in 0..<100 {
            if !sound.isRunning, sound.terminationStatus != 0 {
                throw CallError("Не удалось воспроизвести тестовую фразу.")
            }
            if let cue = cues.dropFirst(startCues).first(where: { $0.line == action }), !sound.isRunning {
                print("Распознано из системного звука: \(transcript.dropFirst(startTranscript).joined(separator: " "))")
                print("Подсказка: \(cue.line)")
                return
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        let actual = transcript.dropFirst(startTranscript).joined(separator: " ")
        throw CallError("Ожидалась команда «\(action)». Распознано: \(actual.isEmpty ? "нет системного звука" : actual)")
    }

}

private final class ProbeMeter {
    private let lock = NSLock()
    private var frames: [Side: Int] = [:]
    private var peak: [Side: Float] = [:]
    func record(_ side: Side, _ samples: [Float]) {
        lock.lock()
        defer { lock.unlock() }
        frames[side, default: 0] += samples.count
        peak[side] = max(peak[side, default: 0], amplitude(samples))
    }
    func report() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        for side in [Side.mine, .customer] {
            print("\(side.rawValue): \(frames[side, default: 0]) отсчётов, пик RMS \(peak[side, default: 0])")
        }
        return frames[.mine, default: 0] > 0 && peak[.customer, default: 0] > 0.01
    }
}


enum UIProbe {
    static func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            let state = CallState()
            state.start(demo: true)
            for _ in 0..<360 {
                if state.mode == .demo, state.cue?.line == "Зафиксируй, кто перенесёт данные" { break }
                if state.issue != nil { break }
                try? await Task.sleep(for: .milliseconds(150))
            }
            guard state.mode == .demo, state.cue?.line == "Зафиксируй, кто перенесёт данные",
                  state.turns.contains(where: { $0.side == .mine }),
                  state.turns.contains(where: { $0.side == .customer }) else {
                fputs("Демо не дошло до финальной команды: \(state.issue ?? "нет расшифровки")\n", stderr)
                exit(1)
            }
            let render = ImageRenderer(content: CallView(state: state))
            guard let image = render.cgImage, image.width >= 400, image.height >= 200 else {
                fputs("Окно команды не отрисовалось\n", stderr)
                exit(1)
            }
            state.stop()
            guard state.mode == .idle, state.cue == nil else { exit(1) }
            print("PASS запуск демо, обе стороны, карточка и остановка в интерфейсе.")
            exit(0)
        }
        app.run()
    }
}
