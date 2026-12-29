import AVFoundation
import Foundation

@MainActor
enum ContinuousChecks {
  private static let voice = Data(repeating: 16, count: Wave.bytesPerSecond / 2)
  private static let pause = Data(count: Wave.bytesPerSecond * 7 / 10)

  static func run() async throws {
    var splitter = PauseSplitter()
    // A short hesitation is not a boundary. Pause detection spans audio callbacks.
    let start = voice + Data(count: Wave.bytesPerSecond / 4) + voice
    let input = start + pause + Data(count: 640) + voice
    var parts = [Data]()
    for i in stride(from: 0, to: input.count, by: 718) {
      parts += splitter.append(input.subdata(in: i..<min(i + 718, input.count)))
    }
    precondition(parts.count == 1 && parts[0].count > start.count)
    precondition(parts[0] + splitter.finish() == input)

    var uninterrupted = Data(repeating: 32, count: 60 * Wave.bytesPerSecond)
    let quiet = 57 * Wave.bytesPerSecond
    uninterrupted.replaceSubrange(quiet..<quiet + 640, with: Data(repeating: 4, count: 640))
    let cuts = splitter.append(uninterrupted)
    precondition(cuts.count == 1 && cuts[0].count == quiet + 320)
    precondition(cuts[0] + splitter.finish() == uninterrupted)
    print("OK • short pauses, uneven buffers, quietest fallback, no lost or duplicate PCM")

    try await longCapture()
    try await queue()
    try await failureAndCancel()
  }

  private static func longCapture() async throws {
    let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    let capture = try AudioCapture(input: format)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1600)!
    buffer.frameLength = 1600
    for i in 0..<1600 {
      buffer.floatChannelData![0][i] = 0.25 * sin(Float(i) * 0.03)
    }
    var samples = 0
    var responses = [String]()
    let session = Transcription(language: "ru") { wav, lang in
      precondition(lang == "ru" && wav.count <= 60 * Wave.bytesPerSecond + 44)
      samples += (wav.count - 44) / 2
      let word = String(responses.count + 1)
      responses.append(word)
      return word
    }
    for _ in 0..<3200 {
      capture.append(buffer)
      session.append(capture.drain())
      await Task.yield()
    }
    precondition(!session.text.isEmpty)
    let result = try await session.finish(capture.finish())
    precondition(samples == 320 * Wave.rate && responses.count >= 6)
    precondition(result == responses.joined(separator: " "))
    print("OK • 320 s of microphone-format PCM, background requests, all samples in order")
  }

  private static func queue() async throws {
    var requests = 0
    var active = false
    let session = Transcription(language: "en") { _, language in
      precondition(!active && language == "en")
      active = true
      defer { active = false }
      requests += 1
      if requests == 1 { throw RecognitionBusy() }
      try await Task.sleep(for: .milliseconds(5))
      return ["First.", "", "Second.", "Third."][requests - 2]
    }
    session.append(voice + pause)
    session.append(voice + pause + voice + pause)
    let result = try await session.finish(voice)
    precondition(result == "First. Second. Third." && requests == 5)
    do {
      _ = try await session.finish(voice)
      preconditionFailure("Double finish")
    } catch is CancellationError {}
    let silent = Transcription(language: "ru") { _, _ in
      preconditionFailure("Digital silence submitted")
    }
    let silence = try await silent.finish(pause)
    precondition(silence.isEmpty)
    print("OK • one serial queue, busy retry, silence, final tail, single result")
  }

  private static func failureAndCancel() async throws {
    var calls = 0
    let failed = Transcription(language: "ru") { _, _ in
      calls += 1
      if calls == 1 { return "Начало." }
      throw UserIssue("Ошибка")
    }
    failed.append(voice + pause + voice + pause)
    do {
      _ = try await failed.finish(voice)
      preconditionFailure("Partial result returned as complete")
    } catch is UserIssue {
      precondition(failed.text == "Начало." && calls == 2)
    }

    var started = false
    let cancelled = Transcription(language: "ru") { _, _ in
      started = true
      try? await Task.sleep(for: .seconds(1))
      return "Поздний ответ."
    }
    let finishing = Task { try await cancelled.finish(voice) }
    while !started { await Task.yield() }
    cancelled.cancel()
    do {
      _ = try await finishing.value
      preconditionFailure("Delivered after cancellation")
    } catch is CancellationError {
      precondition(cancelled.text.isEmpty)
    }
    let stalled = Transcription(language: "ru") { _, _ in
      preconditionFailure("Dispatched after overflow")
    }
    for _ in 0..<4 {
      stalled.append(Data(repeating: 32, count: Wave.bytesPerSecond * 60))
    }
    precondition(stalled.failure != nil)
    stalled.cancel()
    print("OK • service failure, recoverable prefix, cancellation, bounded backlog")
  }

  static func live(_ firstPath: String, _ lastPath: String) async throws {
    let first = Data(try Checks.recording(firstPath).dropFirst(44))
    let last = Data(try Checks.recording(lastPath).dropFirst(44))
    let session = Transcription(language: "ru")
    session.append(first + Data(count: Wave.bytesPerSecond))
    for _ in 0..<500 {
      if !session.text.isEmpty || session.failure != nil { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    if let error = session.failure { throw error }
    guard session.text.lowercased().contains("провер") else {
      throw UserIssue("До остановки не получен текст первой фразы.")
    }
    let text = try await session.finish(last).lowercased()
    guard let a = text.range(of: "провер"), let b = text.range(of: "привет"),
      a.upperBound < b.lowerBound, text.components(separatedBy: "привет").count == 2
    else { throw UserIssue("Нарушен порядок фраз или потерян конец записи.") }
    print("OK • live TinyASR processed the first pause before stop and joined the final word")
  }
}
