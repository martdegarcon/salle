import Foundation

enum Update: Sendable {
    case ready
    case level(Side, Float)
    case turn(Turn)
    case cue(Cue, style: String?)
    case speechStatus(String?)
    case issue(String)
}

enum WorkerKind {
    case speech, coach

    func load() throws -> InferenceWorker {
        switch self {
        case .speech: try LocalWorker("transcribe", model: "ggml-small-q5_1.bin")
        case .coach: try LocalWorker("coach", model: "qwen2.5-1.5b-instruct-q4_k_m.gguf")
        }
    }
}

protocol InferenceWorker {
    func transcribe(_ samples: [Float]) throws -> String
    func generate(_ prompt: String) throws -> String
}

final class Pipeline {
    private let queue = DispatchQueue(label: "local.callcue.pipeline", qos: .userInitiated)
    private let speechQueue = DispatchQueue(label: "local.callcue.speech", qos: .userInitiated)
    private let cueQueue = DispatchQueue(label: "local.callcue.coach", qos: .userInitiated)
    private var speech: InferenceWorker?
    private var coach: InferenceWorker?
    private let loadWorker: (WorkerKind) throws -> InferenceWorker
    private var conversation: Conversation
    private var segmenters: [Side: SpeechSegmenter] = [.mine: SpeechSegmenter(), .customer: SpeechSegmenter()]
    private var lastMeter: [Side: TimeInterval] = [:]
    private var waiting: [(Side, [Float])] = []
    private var transcribing = false
    private var generating = false
    private var revision = 0
    private var requestedRevision = 0
    private var active = true
    private var customerAt: TimeInterval = 0
    private var customerLevel: Float = 0
    private let notify: (Update) -> Void

    init(product: String, loadWorker: @escaping (WorkerKind) throws -> InferenceWorker = { try $0.load() },
         notify: @escaping (Update) -> Void) {
        conversation = Conversation(product: product)
        self.loadWorker = loadWorker
        self.notify = notify
    }

    func prepare() {
        cueQueue.async { self.coach = try? self.loadWorker(.coach) }
        speechQueue.async {
            do {
                self.speech = try self.loadWorker(.speech)
                self.queue.async { if self.active { self.notify(.ready) } }
            } catch {
                self.queue.async { if self.active { self.notify(.issue(error.localizedDescription)) } }
            }
        }
    }

    func accept(_ side: Side, _ samples: [Float], suppressEcho: Bool = true) {
        queue.async {
            guard self.active else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let level = amplitude(samples)
            if now - self.lastMeter[side, default: 0] > 0.09 {
                self.lastMeter[side] = now
                self.notify(.level(side, level))
            }
            if side == .customer && level > 0.014 {
                self.customerAt = now
                self.customerLevel = level
            }
            let echo = suppressEcho && side == .mine && now - self.customerAt < 0.16 && level < self.customerLevel * 0.55
            let usable = echo ? Array(repeating: Float.zero, count: samples.count) : samples
            if let speech = self.segmenters[side]?.accept(usable, level: echo ? 0 : level) {
                if self.waiting.count >= 5 {
                    if let ownSpeech = self.waiting.firstIndex(where: { $0.0 == .mine }) {
                        self.waiting.remove(at: ownSpeech)
                    } else if side == .mine {
                        return
                    } else {
                        self.waiting.removeFirst()
                    }
                }
                self.waiting.append((side, speech))
                self.transcribeNext()
            }
        }
    }

    private func transcribeNext() {
        guard active, !transcribing, !waiting.isEmpty else { return }
        transcribing = true
        let (side, samples) = waiting.removeFirst()
        speechQueue.async {
            let result = Result { try self.transcribeWithRecovery(samples) }
            self.queue.async {
                guard self.active else { return }
                self.transcribing = false
                switch result {
                case .success(let text):
                    self.notify(.speechStatus(nil))
                    if self.conversation.add(side: side, text: text), let turn = self.conversation.turns.last {
                        self.notify(.turn(turn))
                        if side == .customer {
                            self.revision += 1
                            self.refreshCue()
                        }
                    }
                case .failure:
                    self.notify(.speechStatus("Распознавание прервано. Попробую снова на следующей реплике."))
                }
                self.transcribeNext()
            }
        }
    }

    private func transcribeWithRecovery(_ samples: [Float]) throws -> String {
        do {
            let worker = try speech ?? loadWorker(.speech)
            speech = worker
            return try worker.transcribe(samples)
        } catch {
            speech = nil
            queue.async {
                if self.active { self.notify(.speechStatus("Перезапускаю распознавание…")) }
            }
            let replacement = try loadWorker(.speech)
            let text = try replacement.transcribe(samples)
            speech = replacement
            return text
        }
    }

    private func refreshCue() {
        if let priority = conversation.takePriorityCue() {
            requestedRevision = revision
            publish(priority)
            return
        }
        publish(conversation.fallbackCue())
        generateNext()
    }

    private func publish(_ cue: Cue) {
        notify(.cue(cue, style: conversation.communicationStyle?.style))
    }

    private func generateNext() {
        guard active, !generating, requestedRevision < revision else { return }
        generating = true
        requestedRevision = revision
        let current = revision
        let prompt = conversation.prompt()
        cueQueue.async {
            let response: String?
            do {
                if self.coach == nil { self.coach = try self.loadWorker(.coach) }
                response = try self.coach?.generate(prompt)
            } catch {
                self.coach = nil
                response = nil
            }
            self.queue.async {
                guard self.active else { return }
                self.generating = false
                if current == self.revision, let response, !response.isEmpty {
                    let cue = self.conversation.cue(from: response)
                    self.publish(cue)
                }
                self.generateNext()
            }
        }
    }

    func stop() {
        queue.async {
            self.active = false
            self.waiting.removeAll()
            self.speechQueue.async { self.speech = nil }
            self.cueQueue.async { self.coach = nil }
        }
    }
}

struct DemoClip {
    let side: Side
    let samples: [Float]

    static func load() throws -> [DemoClip] {
        try [Side.mine, .customer, .mine, .customer].enumerated().map { index, side in
            guard let url = Bundle.main.url(forResource: "demo-\(index + 1)", withExtension: "f32") else {
                throw CallError("Демонстрационная запись отсутствует.")
            }
            let data = try Data(contentsOf: url)
            guard data.count % 4 == 0 else { throw CallError("Повреждена демонстрационная запись.") }
            let samples = data.withUnsafeBytes { raw in
                (0..<(raw.count / 4)).map { raw.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self) }
            }
            return DemoClip(side: side, samples: samples)
        }
    }
}
