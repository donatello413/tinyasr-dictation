import Foundation

// Only the command-line test target uses the original Docker transport.
#if SERVER_TESTS
  typealias SpeechEngine = API
  typealias SpeechStream = SpeechSocket
#else

  private func decoded(_ value: UnsafeMutablePointer<CChar>?) throws -> String {
    guard let value else { throw UserIssue("Не удалось распознать фрагмент записи.") }
    defer { dictation_free_text(value) }
    return String(cString: value).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  // Loading and inference run outside MainActor. Rust keeps the immutable models
  // alive for the process; the model directory is always local to this bundle.
  actor SpeechEngine {
    private static let shared = SpeechEngine()
    private var loaded = false

    // The command-line check loads the actual .app resources with no UI,
    // microphone, hotkeys, clipboard, or external service.
    static func verifyBundle() -> Bool {
      guard let resources = Bundle.main.resourceURL,
        dictation_load(resources.appendingPathComponent("Models").path) else { return false }
      let wav = Wave.file(Data(count: Wave.bytesPerSecond))
      return wav.withUnsafeBytes { raw in
        guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
        return (try? decoded(dictation_transcribe(bytes, raw.count, "ru"))) == ""
      }
    }

    private func load() -> Bool {
      if !loaded {
        #if DICTATION_TESTS
          let directory = URL(fileURLWithPath: CommandLine.arguments[0])
            .deletingLastPathComponent().appendingPathComponent("engine/Models")
        #else
          guard let resources = Bundle.main.resourceURL else { return false }
          let directory = resources.appendingPathComponent("Models")
        #endif
        loaded = directory.path.withCString { dictation_load($0) }
      }
      return loaded
    }

    static func healthy() async -> Bool { await shared.load() }

    static func transcribe(_ wav: Data, language: String) async throws -> String {
      try await shared.run(wav, language)
    }

    private func run(_ wav: Data, _ language: String) throws -> String {
      try Task.checkCancellation()
      guard load() else { throw UserIssue("Не удалось загрузить модели TinyASR.") }
      let text = try wav.withUnsafeBytes { bytes -> String in
        guard !bytes.isEmpty, let base = bytes.bindMemory(to: UInt8.self).baseAddress else {
          throw UserIssue("Запись пуста.")
        }
        return try decoded(dictation_transcribe(base, bytes.count, language))
      }
      try Task.checkCancellation()
      return text
    }
  }

  // A stream has a private Rust segment. ARC retains it until any in-flight
  // native call returns, even when Esc closes the stream during recognition.
  private actor PreviewDecoder {
    private let handle: OpaquePointer

    init(language: String) throws {
      guard let handle = dictation_preview_new(language) else {
        throw UserIssue("Не удалось включить предварительное распознавание.")
      }
      self.handle = handle
    }

    deinit { dictation_preview_free(handle) }

    func feed(_ pcm: Data) throws -> String {
      try Task.checkCancellation()
      return try pcm.withUnsafeBytes { raw in
        guard !raw.isEmpty, let bytes = raw.bindMemory(to: UInt8.self).baseAddress else {
          throw UserIssue("Нет данных для распознавания.")
        }
        return try decoded(dictation_preview_push(handle, bytes, raw.count))
      }
    }

    func finish(_ count: Int) throws -> String {
      try Task.checkCancellation()
      return try decoded(dictation_preview_finish(handle, count))
    }
  }

  @MainActor
  final class SpeechStream {
    private let language: String
    private var decoder: PreviewDecoder?
    private(set) var sent = 0

    init(language: String) { self.language = language }

    func close() {
      decoder = nil
      sent = 0
    }

    func feed(_ data: Data) async throws -> String {
      if decoder == nil {
        guard await SpeechEngine.healthy() else { throw UserIssue("Модели недоступны.") }
        try Task.checkCancellation()
        decoder = try PreviewDecoder(language: language)
      }
      guard let decoder else { throw CancellationError() }
      let text = try await decoder.feed(data)
      try Task.checkCancellation()
      guard self.decoder === decoder else { throw CancellationError() }
      sent += data.count
      return text
    }

    func finish(bytes: Int) async throws -> String {
      guard let decoder, bytes > 0, bytes <= sent else {
        throw UserIssue("Не удалось определить границу фразы.")
      }
      let text = try await decoder.finish(bytes)
      try Task.checkCancellation()
      guard self.decoder === decoder else { throw CancellationError() }
      sent = 0
      return text
    }
  }
#endif
