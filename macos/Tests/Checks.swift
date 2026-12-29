import AVFoundation
import AppKit
import Foundation

@main
struct Checks {
  static func main() async {
    do {
      try await run()
    } catch {
      print(error.localizedDescription)
      exit(1)
    }
  }

  static func run() async throws {
    modifierSides()
    insertion()
    try gestures()
    try languageSelection()
    try audio()
    try await ContinuousChecks.run()
    try await LiveChecks.controls()
    await LiveChecks.insertion()
    try await LiveChecks.releaseAndPaste()
    if CommandLine.arguments.count > 1 {
      guard CommandLine.arguments.count == 6 else {
        throw UserIssue("Нужны две фразы и три коротких слова.")
      }
      guard await SpeechEngine.healthy() else {
        throw UserIssue("Не удалось инициализировать выбранный движок TinyASR.")
      }
      #if !SERVER_TESTS
        try await invalidInput()
      #endif
      try await speech("ru", CommandLine.arguments[1])
      try await speech("en", CommandLine.arguments[2])
      try await shortSpeech(CommandLine.arguments[3])
      try await isolatedWords(CommandLine.arguments[4], CommandLine.arguments[5])
      try await bilingual(CommandLine.arguments[1], CommandLine.arguments[2])
      try await ContinuousChecks.live(CommandLine.arguments[1], CommandLine.arguments[3])
      try await LiveChecks.server(
        CommandLine.arguments[1], CommandLine.arguments[2], CommandLine.arguments[3])
    }
  }

  #if !SERVER_TESTS
    @MainActor
    static func invalidInput() async throws {
      let silence = Data(count: Wave.bytesPerSecond)
      for (data, lang) in [(Data(), "ru"), (silence, "auto"), (Wave.file(silence), "xx")] {
        do {
          _ = try await SpeechEngine.transcribe(data, language: lang)
          preconditionFailure("Malformed WAV or unsupported language was accepted")
        } catch is UserIssue {}
      }
      let stream = SpeechStream(language: "ru")
      defer { stream.close() }
      do {
        _ = try await stream.feed(Data([1]))
        preconditionFailure("An incomplete PCM16 sample was accepted")
      } catch is UserIssue {}
      _ = try await stream.feed(silence)
      for boundary in [0, 1, silence.count + 2] {
        do {
          _ = try await stream.finish(bytes: boundary)
          preconditionFailure("An invalid segment boundary was accepted")
        } catch is UserIssue {}
      }
      let text = try await stream.finish(bytes: silence.count)
      precondition(text.isEmpty && stream.sent == 0)
      print("OK • invalid WAV, language, PCM16 and segment boundaries, recovery")
    }
  #endif

  static func languageSelection() throws {
    var options = Preferences()
    options.language = "auto"
    let saved = try JSONEncoder().encode(options)
    let restored = try JSONDecoder().decode(Preferences.self, from: saved)
    precondition(restored == options)
    #if SERVER_TESTS
      for lang in ["ru", "en"] {
        precondition(API.accepts(requested: "auto", detected: lang, text: "OK"))
        precondition(API.accepts(requested: lang, detected: lang, text: "OK"))
      }
      precondition(!API.accepts(requested: "ru", detected: "en", text: "OK"))
      precondition(!API.accepts(requested: "auto", detected: "auto", text: "OK"))
      precondition(!API.accepts(requested: "auto", detected: "und", text: "OK"))
      precondition(API.accepts(requested: "auto", detected: "und", text: ""))
      print("OK • auto language preference and API response validation")
    #else
      print("OK • auto language preference")
    #endif
  }

  @MainActor
  static func bilingual(_ russian: String, _ english: String) async throws {
    let ru = Data(try recording(russian).dropFirst(44))
    let en = Data(try recording(english).dropFirst(44))
    let pause = Data(count: Wave.bytesPerSecond)
    let silence = try await SpeechEngine.transcribe(Wave.file(pause), language: "auto")
    guard silence.isEmpty else { throw UserIssue("На тишине появился текст в авторежиме.") }
    let session = Transcription(language: "auto")
    session.append(ru + pause)
    session.append(en + pause)
    let text = try await session.finish(ru).lowercased()
    let pieces = text.components(separatedBy: "speech")
    guard pieces.count == 2, pieces.allSatisfy({ $0.contains("провер") }) else {
      throw UserIssue("Автоопределение не сохранило порядок фраз RU → EN → RU.")
    }
    print("OK • auto language, silence and RU → EN → RU in one dictation")
  }

  static func modifierSides() {
    for (trigger, code, flag, side) in [
      (Trigger.rightOption, UInt16(61), NSEvent.ModifierFlags.option, UInt(0x40)),
      (.leftOption, 58, .option, 0x20),
      (.rightControl, 62, .control, 0x2000),
      (.leftControl, 59, .control, 0x01),
      (.rightCommand, 54, .command, 0x10),
      (.leftCommand, 55, .command, 0x08),
    ] {
      let exact = NSEvent.ModifierFlags(rawValue: flag.rawValue | side)
      precondition(trigger.keyCode == code)
      precondition(trigger.edge(code: code, flags: exact) == .down)
      precondition(trigger.edge(code: code, flags: flag) == .down)
      precondition(trigger.edge(code: code, flags: .capsLock) == .up)
      precondition(
        trigger.edge(code: code, flags: [flag, flag == .command ? .option : .command]) == .other)
      precondition(trigger.edge(code: code, flags: [flag, .shift]) == .other)
    }
    precondition(Trigger.rightOption.edge(code: 58, flags: .option) == .other)
    let both = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.option.rawValue | 0x60)
    precondition(Trigger.rightOption.edge(code: 61, flags: both) == .other)
    let left = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.option.rawValue | 0x20)
    precondition(Trigger.rightOption.edge(code: 61, flags: left) == .other)
    let otherSide = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.command.rawValue | 0x08)
    precondition(Trigger.rightCommand.edge(code: 54, flags: otherSide) == .other)
    var preferences = Preferences()
    for (trigger, legend) in [
      (Trigger.rightOption, "⌥"), (.leftControl, "⌃"), (.rightCommand, "⌘"),
    ] {
      preferences.trigger = trigger
      precondition(preferences.keyLegends == [legend])
    }
    preferences.trigger = .custom
    precondition(preferences.keyLegends == ["⌃", "⌥", "␣"])
    preferences.shortcut.title = "⌃⌥⇧⌘Я"
    precondition(preferences.keyLegends == ["⌃", "⌥", "⇧", "⌘", "Я"])
    print("OK • Option / Control / Command, modifier sides, chords and key legends")
  }

  static func insertion() {
    // Stand-ins for AX identity comparisons only. No access to other apps or the pasteboard.
    let window = AXUIElementCreateApplication(10)
    let field = AXUIElementCreateApplication(11)
    let other = AXUIElementCreateApplication(12)
    func target(
      _ element: AXUIElement?, win: AXUIElement? = nil,
      pid: pid_t = 55, secure: Bool = false
    ) -> InputTarget {
      InputTarget(pid: pid, element: element, window: win, secure: secure)
    }
    let editor = target(window, win: window)
    precondition(editor.matches(target(window, win: window)))
    precondition(editor.matches(target(nil, win: window)))
    precondition(target(field, win: window).matches(target(other, win: window)))
    precondition(!editor.matches(target(field, win: other)))
    precondition(!editor.matches(target(field, win: window, pid: 56)))
    precondition(!editor.matches(target(field, win: window, secure: true)))
    precondition(!target(field, win: window, secure: true).matches(editor))
    precondition(!editor.matches(nil))
    precondition(!editor.matches(target(window)))
    precondition(target(field).matches(target(field)))
    precondition(!target(field).matches(target(other)))
    let start = Activity(keys: 2, left: 5, right: 1, other: 0)
    var next = start
    next.left += 1
    precondition(start.interrupts(.idle, now: next))
    precondition(!start.interrupts(.holding, now: next))
    next.keys += 1
    precondition(start.interrupts(.holding, now: next))
    print("OK • caret moves, window-only editors, secure input, switches and clicks")
  }

  static func gestures() throws {
    let defaults = Preferences()
    precondition(defaults.trigger == .rightOption && defaults.hold && defaults.doubleTap)
    precondition(defaults.trigger.keyCode == 61 && defaults.language == "ru")
    precondition(Trigger.leftOption.keyCode == 58 && Trigger.leftControl.keyCode == 59)
    let stored = try JSONEncoder().encode(defaults)
    let restored = try JSONDecoder().decode(Preferences.self, from: stored)
    precondition(restored == defaults)
    var g = Gesture(defaults)
    g.down(1)
    precondition(g.up(1.12) == nil && g.mode == .idle)
    precondition(g.tick(1.5) == nil && !g.pending)
    g.down(2)
    precondition(g.tick(2.25) == nil)
    precondition(g.tick(2.32) == .start(.holding))
    g.down(2.34)
    precondition(g.tick(2.6) == nil)
    precondition(g.up(2.71) == .finish)
    precondition(g.up(2.9) == nil)
    g.down(3)
    precondition(g.interrupt() == nil)
    precondition(g.tick(3.7) == nil && g.up(3.8) == nil)
    g.down(4)
    precondition(g.tick(4.5) == .start(.holding))
    precondition(g.interrupt() == .cancel)
    precondition(g.up(4.8) == nil)
    func double(_ start: Double, _ expected: Gesture.Action) {
      g.down(start)
      precondition(g.up(start + 0.06) == nil)
      g.down(start + 0.16)
      precondition(g.up(start + 0.23) == expected)
    }
    double(5, .start(.locked))
    precondition(g.tick(6) == nil && g.mode == .locked)
    g.down(6)
    precondition(g.up(6.1) == nil && g.mode == .locked)
    precondition(g.interrupt() == nil && g.mode == .locked)
    double(7, .finish)
    double(8, .start(.locked))
    g.reset()
    precondition(g.mode == .idle && !g.pending)
    g.down(9)
    precondition(g.up(9.1) == nil)
    g.down(9.5)
    precondition(g.up(9.55) == nil)
    var config = defaults
    config.hold = false
    g = Gesture(config)
    g.down(10)
    precondition(g.tick(10.9) == nil && g.up(11) == nil)
    double(12, .start(.locked))
    double(13, .finish)
    config.hold = true
    config.doubleTap = false
    config.holdMS = 500
    g = Gesture(config)
    g.down(14)
    precondition(g.up(14.1) == nil)
    g.down(14.2)
    precondition(g.up(14.3) == nil)
    g.down(15)
    precondition(g.tick(15.4) == nil && g.tick(15.51) == .start(.holding))
    precondition(g.up(16) == .finish)
    config.holdMS = 0
    g = Gesture(config)
    precondition(g.down(17) == .start(.holding))
    precondition(g.down(17.01) == nil && g.tick(17.02) == nil)
    precondition(g.up(17.12) == .finish && g.up(17.13) == nil)
    precondition(g.down(18) == .start(.holding) && g.interrupt() == .cancel)
    config.doubleTap = true
    precondition(config.holdMS == 150)
    g = Gesture(config)
    precondition(g.down(19) == nil && g.tick(19.1) == nil && g.up(19.12) == nil)
    precondition(g.down(19.2) == nil && g.up(19.3) == .start(.locked))
    print("OK • delayed and immediate hold, double tap, cancellation, chords, preferences")
  }

  static func audio() throws {
    for rate in [16_000, 44_100, 48_000] {
      let channels: AVAudioChannelCount = rate == 48_000 ? 2 : 1
      let fmt = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: channels)!
      let capture = try AudioCapture(input: fmt)
      var offset = 0
      while offset < rate {
        let frames = min(1024, rate - offset)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 1024)!
        buf.frameLength = AVAudioFrameCount(frames)
        for channel in 0..<Int(channels) {
          for i in 0..<frames {
            buf.floatChannelData![channel][i] = Float(sin(Double(i + offset) * 0.09)) * 0.3
          }
        }
        capture.append(buf)
        offset += frames
      }
      let result = Wave.file(try capture.finish())
      precondition(Array(result[0..<4]) == Array("RIFF".utf8))
      precondition(Array(result[8..<12]) == Array("WAVE".utf8))
      precondition(Array(result[20..<28]) == [1, 0, 1, 0, 128, 62, 0, 0])
      precondition(Array(result[32..<36]) == [2, 0, 16, 0])
      precondition(abs(result.count - 32_044) < 128)
      precondition(result.suffix(8000).contains { $0 != 0 })
      print("OK • \(rate) Hz × \(channels) → WAV \(result.count) bytes")
    }
  }

  static func recording(_ path: String) throws -> Data {
    let source = try AVAudioFile(forReading: URL(fileURLWithPath: path))
    let capture = try AudioCapture(input: source.processingFormat)
    let buffer = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: 1024)!
    while source.framePosition < source.length {
      try source.read(into: buffer)
      capture.append(buffer)
    }
    return Wave.file(try capture.finish())
  }

  static func shortSpeech(_ path: String) async throws {
    // Wave.file produces a 44-byte PCM16 header. Keep the utterance identical
    // while moving its onset across the former one-second read boundaries.
    let speech = try recording(path).dropFirst(44)
    var missed = [Int]()
    // With 5 s of lead-in the WAV exceeds the retry limit and tests the first pass alone.
    let delays = [0, 500, 1000, 1500, 2000, 5000]
    for delay in delays {
      var pcm = Data(count: delay * Wave.rate * 2 / 1000)
      pcm.append(speech)
      let text = try await SpeechEngine.transcribe(Wave.file(pcm), language: "ru")
      if !text.lowercased().contains("привет") { missed.append(delay) }
    }
    let quiet = Wave.file(Data(count: 2 * Wave.rate * 2))
    let silence = try await SpeechEngine.transcribe(quiet, language: "ru")
    guard missed.isEmpty else {
      throw UserIssue("Не удалось распознать «Привет» при задержках в миллисекундах \(missed).")
    }
    guard silence.isEmpty else { throw UserIssue("На записи тишины появился текст.") }
    print("OK • short speech at \(delays) ms, silence stays empty")
  }

  @MainActor static func isolatedWords(_ two: String, _ three: String) async throws {
    let socket = SpeechStream(language: "ru")
    defer { socket.close() }
    for (path, expected, number) in [(two, "два", "2"), (three, "три", "3")] {
      func matches(_ text: String) -> Bool {
        let word = text.trimmingCharacters(in: .punctuationCharacters).lowercased()
        return word == expected || word == number
      }
      let samples = Data(try recording(path).dropFirst(44))
      for delay in [0, 500, 1000, 1500, 2000] {
        let pcm = Data(count: delay * Wave.bytesPerSecond / 1000) + samples
        let result = try await SpeechEngine.transcribe(Wave.file(pcm), language: "ru")
        guard matches(result) else {
          throw UserIssue("Ошибка для «\(expected)» после \(delay) мс тишины.")
        }
      }
      // Key-up at the last audible sample. Feed the final bytes separately.
      let pcm = samples.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
      let threshold = (pcm.map { abs(Int($0)) }.max() ?? 0) / 100
      guard let first = pcm.firstIndex(where: { abs(Int($0)) > threshold }),
        let last = pcm.lastIndex(where: { abs(Int($0)) > threshold })
      else { throw UserIssue("Нет тестового сигнала.") }
      let tight = samples.subdata(in: (first * 2)..<((last + 1) * 2))
      let quiet = pcm[first...last].map { $0 / 32 }.withUnsafeBytes { Data($0) }
      let soft = try await SpeechEngine.transcribe(Wave.file(quiet), language: "ru")
      guard matches(soft) else { throw UserIssue("Пропуск тихого слова «\(expected)».") }
      let automatic = try await SpeechEngine.transcribe(Wave.file(tight), language: "auto")
      guard matches(automatic) else { throw UserIssue("Автоопределение потеряло «\(expected)».") }
      _ = try await socket.feed(Data(tight.dropLast(320)))
      _ = try await socket.feed(Data(tight.suffix(320)))
      let result = try await socket.finish(bytes: tight.count)
      guard matches(result) else { throw UserIssue("Поток потерял слово «\(expected)».") }
    }
    var seed: UInt32 = 37
    let noise = (0..<Wave.rate).map { _ -> Int16 in
      seed = 1_664_525 &* seed &+ 1_013_904_223
      return Int16(seed >> 23) - 256
    }.withUnsafeBytes { Data($0) }
    for lang in ["ru", "auto"] {
      let text = try await SpeechEngine.transcribe(Wave.file(noise), language: lang)
      guard text.isEmpty else { throw UserIssue("Появился текст на записи шума.") }
    }
    print("OK • single words via file and stream, quiet, auto, no trailing silence, noise")
  }

  static func speech(_ lang: String, _ path: String) async throws {
    let wav = try recording(path)
    let text = try await SpeechEngine.transcribe(wav, language: lang).lowercased()
    let valid = lang == "ru" ? text.contains("провер") : text.contains("speech")
    guard valid else { throw UserIssue("Не распознана контрольная фраза \(lang).") }
    print("OK • \(lang) synthetic audio → TinyASR → \(text.count) characters")
  }
}
