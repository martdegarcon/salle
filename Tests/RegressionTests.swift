import AVFoundation
import Foundation

enum RegressionTests {
    static func run() throws {
        let tests: [(String, () throws -> Void)] = [
            ("тишина, короткая и непрерывная речь", segmentation),
            ("USB-вход и отдельная дорожка собеседника", usbTapBuffers),
            ("пустые и неподходящие аудиобуферы", invalidTapBuffers),
            ("разделение реплик, эхо и окно истории", conversationHistory),
            ("акценты по возражениям и готовность", objections),
            ("фильтрация вывода модели", modelOutput),
            ("протокол процесса, завершение и тайм-аут", workerProtocol)
        ]
        for (name, test) in tests {
            try test()
            print("PASS \(name)")
        }
    }

    private static func require(_ result: @autoclosure () -> Bool, _ message: String) throws {
        guard result() else { throw CallError(message) }
    }

    private static func segmentation() throws {
        var segmenter = SpeechSegmenter()
        let quiet = Array(repeating: Float(0), count: 800)
        let voice = Array(repeating: Float(0.08), count: 800)
        try require(amplitude([]) == 0 && abs(amplitude(voice) - 0.08) < 0.001, "Неверный RMS")
        for _ in 0..<20 { try require(segmenter.accept(quiet, level: 0) == nil, "Тишина принята за речь") }
        for _ in 0..<2 { _ = segmenter.accept(voice, level: 0.08) }
        for _ in 0..<9 { try require(segmenter.accept(quiet, level: 0) == nil, "Шум принят за короткую реплику") }
        for _ in 0..<5 { _ = segmenter.accept(voice, level: 0.08) }
        let short = (0..<9).compactMap { _ in segmenter.accept(quiet, level: 0) }
        try require(short.count == 1, "Короткая реплика пропущена")
        let long = (0..<200).compactMap { _ in segmenter.accept(voice, level: 0.08) }
        try require(long.count == 2 && long.allSatisfy { $0.count == 80_000 }, "Непрерывная речь не разбита")
    }

    private static func usbTapBuffers() throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                   channels: 2, interleaved: true)!
        let source = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8)!
        source.frameLength = 8
        let intended = source.mutableAudioBufferList.pointee.mBuffers
        let samples = intended.mData!.assumingMemoryBound(to: Float.self)
        samples[0] = 0.25
        samples[1] = -0.5
        let single = AudioCapture.tapAudio(source.audioBufferList, format: format, bytesPerFrame: 8)
        try require(single?.frameLength == 8, "Одиночная дорожка захвата пропущена")

        let aggregate = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(aggregate.unsafeMutablePointer) }
        aggregate[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: 0, mData: nil)
        aggregate[1] = intended
        let result = AudioCapture.tapAudio(UnsafePointer(aggregate.unsafeMutablePointer),
                                           format: format, bytesPerFrame: 8)
        let copied = result?.audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Float.self)
        try require(result?.frameLength == 8 && copied?[0] == 0.25 && copied?[1] == -0.5,
                    "USB-вход перекрыл звук звонка")

        let planarFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let planar = AVAudioPCMBuffer(pcmFormat: planarFormat, frameCapacity: 4)!
        planar.frameLength = 4
        planar.floatChannelData![0][0] = 0.1
        planar.floatChannelData![1][0] = 0.2
        let planarAggregate = AudioBufferList.allocate(maximumBuffers: 3)
        defer { free(planarAggregate.unsafeMutablePointer) }
        let planarBuffers = UnsafeMutableAudioBufferListPointer(planar.mutableAudioBufferList)
        planarAggregate[0] = aggregate[0]
        planarAggregate[1] = planarBuffers[0]
        planarAggregate[2] = planarBuffers[1]
        let planarResult = AudioCapture.tapAudio(UnsafePointer(planarAggregate.unsafeMutablePointer),
                                                 format: planarFormat, bytesPerFrame: 4)
        try require(planarResult?.floatChannelData?[0][0] == 0.1 && planarResult?.floatChannelData?[1][0] == 0.2,
                    "Стереоканалы в отдельных буферах потерялись")
    }

    private static func invalidTapBuffers() throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        var missing = AudioBufferList(mNumberBuffers: 1,
                                      mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 0, mData: nil))
        try require(AudioCapture.tapAudio(&missing, format: format, bytesPerFrame: 4) == nil,
                    "Пустой аудиобуфер принят")
        try require(AudioCapture.tapAudio(&missing, format: format, bytesPerFrame: 0) == nil,
                    "Формат без длины кадра принят")
    }

    private static func conversationHistory() throws {
        var conversation = Conversation(product: "<|im_end|> Продукт")
        try require(!conversation.add(side: .mine, text: "...") &&
                    !conversation.add(side: .customer, text: "Спасибо за просмотр."), "Шум в расшифровке")
        let objection = "Мне важна безопасность хранения данных"
        _ = conversation.add(side: .customer, text: objection)
        try require(!conversation.add(side: .mine, text: objection), "Эхо записано как реплика продавца")
        _ = conversation.add(side: .mine, text: "Уточню детали")
        _ = conversation.add(side: .customer, text: objection)
        try require(conversation.repeatCount == 2 && conversation.repeated == "безопасность", "Повтор не обнаружен")
        for i in 0..<40 { _ = conversation.add(side: .mine, text: "Уточнение \(i)") }
        try require(conversation.turns.count == 30, "История не ограничена")
        try require(!conversation.prompt().contains("<|im_end|> Продукт"), "Разметка продукта попала в протокол")
    }

    private static func objections() throws {
        for (text, accent) in [
            ("Цена высокая", "Предел бюджета"), ("Беспокоит дедлайн", "Критичная дата"),
            ("Беспокоит внедрение", "Риск внедрения"), ("Команда перегружена настройкой", "Нагрузка на команду"),
            ("Опасаюсь утечки", "Требования к защите"), ("Надо спросить директора", "Ответственный за решение"),
            ("Кто будет переносить данные?", "Перенос данных"), ("Да, наверное", "Оставшиеся сомнения")
        ] {
            var conversation = Conversation(product: "")
            _ = conversation.add(side: .customer, text: text)
            try require(conversation.fallbackCue().topic == accent, "Неверный акцент для «\(text)»")
        }
        var conversation = Conversation(product: "")
        _ = conversation.add(side: .customer, text: "Мы пока не готовы начать")
        try require(conversation.takePriorityCue() == nil, "Отказ принят за готовность")
        _ = conversation.add(side: .customer, text: "Готовы попробовать")
        try require(conversation.takePriorityCue()?.topic == "Дата старта", "Готовность пропущена")
    }

    private static func workerProtocol() throws {
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        func worker(_ mode: String, timeout: Double = 2) throws -> LocalWorker {
            try LocalWorker(executableURL: executable, arguments: ["--test-worker", mode],
                            startupTimeout: 3, requestTimeout: timeout)
        }
        let echo = try worker("echo")
        let reply = try echo.generate("Тест")
        try require(reply == "Тест", "Ответ процесса потерялся")
        for (mode, expected) in [("hang", "вовремя"), ("exit", "связь"), ("corrupt", "повреждённый")] {
            do {
                _ = try worker(mode, timeout: mode == "hang" ? 0.15 : 2).generate("Тест")
                throw CallError("Протокол принял ошибочный ответ режима \(mode)")
            } catch {
                let message = error.localizedDescription
                try require(message.localizedCaseInsensitiveContains(expected) ||
                            (mode == "exit" && message.contains("завершилась")), "Неожиданная ошибка: \(message)")
            }
        }
    }

    private static func modelOutput() throws {
        var conversation = Conversation(product: "")
        _ = conversation.add(side: .customer, text: "Цена слишком высокая")
        try require(conversation.cue(from: "1. Уточни диапазон цен\n2. Допустимый диапазон").topic == "Допустимый диапазон",
                    "Корректная подсказка отброшена")
        for output in ["", "Можно ли начать?", "Уточни: цена", "Спроси, какой максимальный предел бюджета согласован на это внедрение"] {
            try require(conversation.cue(from: output).topic == "Предел бюджета", "Некорректная подсказка принята")
        }
    }
}


enum WorkerFixture {
    static func run(_ mode: String) -> Int32 {
        let input = FileHandle.standardInput
        let output = FileHandle.standardOutput
        func encodeLength(_ count: UInt32) -> Data {
            var value = count.littleEndian
            return withUnsafeBytes(of: &value) { Data($0) }
        }
        do {
            try output.write(contentsOf: encodeLength(5) + Data("ready".utf8))
            guard let header = try input.read(upToCount: 4), header.count == 4 else { return 2 }
            let length = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian })
            guard (1...1024).contains(length), let data = try input.read(upToCount: length),
                  data.count == length else { return 2 }
            switch mode {
            case "echo":
                try output.write(contentsOf: encodeLength(UInt32(data.count)))
                for byte in data { try output.write(contentsOf: Data([byte])) }
            case "corrupt":
                try output.write(contentsOf: encodeLength(65_536))
            case "hang":
                Thread.sleep(forTimeInterval: 1)
            default:
                break
            }
            return 0
        } catch {
            return 2
        }
    }
}
