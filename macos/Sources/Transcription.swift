import Foundation

// PCM16 mono at 16 kHz. Split *inside* a pause to keep some room around
// both words. A quiet frame is a boundary hint, never a reason to drop audio.
struct PauseSplitter {
  private var meter = VoiceMeter()
  private(set) var buffer = Data()
  private var scanned = 0
  private var quietFrames = 0
  private var heardSound = false
  private var bestCut = 0
  private var lowestLevel = Double.infinity

  mutating func append(_ pcm: Data) -> [Data] {
    guard !pcm.isEmpty else { return [] }
    buffer.append(pcm)
    let frame = VoiceMeter.frame
    var parts = [Data]()
    while scanned + frame <= buffer.count {
      let (level, quiet) = meter.measure(buffer, at: scanned)
      scanned += frame
      if quiet {
        quietFrames += 1
      } else {
        heardSound = true
        quietFrames = 0
      }

      // Prefer a 700 ms pause. After 25 seconds accept 240 ms breaths too.
      let pause = scanned < 25 * Wave.bytesPerSecond ? 35 : 12
      if heardSound && quietFrames >= pause {
        parts.append(split(at: scanned - (quietFrames / 2) * frame))
        continue
      }

      // Uninterrupted speech or steady noise: choose the quietest frame in
      // the last five seconds. This limits the request, never the session.
      if scanned >= 55 * Wave.bytesPerSecond && level < lowestLevel {
        lowestLevel = level
        bestCut = scanned - frame / 2
      }
      if scanned >= 60 * Wave.bytesPerSecond {
        parts.append(split(at: bestCut))
      }
    }
    return parts
  }

  private mutating func split(at index: Int) -> Data {
    let part = buffer.prefix(index)
    let rest = Data(buffer.dropFirst(index))
    self = PauseSplitter()
    buffer = rest
    return part
  }

  mutating func finish() -> Data {
    defer { self = PauseSplitter() }
    return buffer
  }
}

struct RecognitionBusy: LocalizedError {
  var errorDescription: String? { "TinyASR сейчас обрабатывает другую запись." }
}

// One consumer per dictation. Recognition and previews run outside MainActor.
// MainActor serializes the queue with finish, pause and cancellation.
@MainActor
final class Transcription {
  typealias Recognize = (Data, String) async throws -> String

  private let language: String
  private let recognize: Recognize
  private var splitter = PauseSplitter()
  private var stream: SpeechStream?
  private var paused = false
  private(set) var usingPhraseFallback = false
  var onPreview: ((String, String) -> Void)?
  private var displayedDraft = false

  private var canStream: Bool {
    guard let stream, !closed, !paused else { return false }
    return splitter.buffer.count - stream.sent >= Wave.bytesPerSecond / 10
  }
  private var queue = [Data]()
  private var queuedBytes = 0
  private var worker: Task<Void, Never>?
  private var closed = false
  private var cancelled = false
  private(set) var failure: Error?
  private(set) var text = ""
  // A provisional result is only available for manual recovery. It is never
  // automatically substituted for a final transcript.
  private(set) var unconfirmed = ""
  var recoverableText: String { text.isEmpty ? unconfirmed : text }

  init(language: String, streaming: Bool = false, recognize: @escaping Recognize = SpeechEngine.transcribe) {
    self.language = language
    if streaming { stream = SpeechStream(language: language) }
    self.recognize = recognize
  }

  func append(_ pcm: Data) {
    guard !closed, !paused, failure == nil else { return }
    for part in splitter.append(pcm) { enqueue(part) }
    schedule()
  }

  func pause(_ tail: Data) {
    guard !closed, !paused else { return }
    append(tail)
    paused = true
    enqueue(splitter.finish())
    if worker == nil { stream?.close() }
  }

  func resume() { paused = false }

  private func enqueue(_ pcm: Data) {
    // Skip exact digital silence, including the remainder of the last pause.
    guard failure == nil, !pcm.isEmpty, stream != nil || pcm.contains(where: { $0 != 0 }) else {
      return
    }
    guard queuedBytes + pcm.count <= 120 * Wave.bytesPerSecond else {
      failure = UserIssue("Распознавание не успевает за записью.")
      return
    }
    queue.append(pcm)
    queuedBytes += pcm.count
    schedule()
  }

  private func schedule() {
    if worker == nil, failure == nil, !queue.isEmpty || canStream {
      worker = Task { await self.process() }
    }
  }

  private func process() async {
    defer {
      worker = nil
      if closed || paused || failure != nil { stream?.close() }
    }
    while !Task.isCancelled, failure == nil, !queue.isEmpty || canStream {
      do {
        let piece: String
        if let stream {
          if let pcm = queue.first, stream.sent >= pcm.count {
            // The splitter cuts inside an already streamed pause. The following
            // segment starts at that cut, so its first samples are replayed.
            piece = try await stream.finish(bytes: pcm.count)
          } else {
            let frame = nextFrame(from: stream.sent)
            let draft = try await stream.feed(frame)
            try Task.checkCancellation()
            if !draft.isEmpty { unconfirmed = draft }
            if !closed && (!draft.isEmpty || displayedDraft) {
              displayedDraft = !draft.isEmpty
              onPreview?(joined(draft), draft)
            }
            continue
          }
        } else {
          piece = try await request(Wave.file(queue[0]))
        }
        try Task.checkCancellation()
        queuedBytes -= queue.removeFirst().count
        text = joined(piece)
        if !piece.isEmpty { unconfirmed = "" }
        if !closed && (!piece.isEmpty || displayedDraft) { onPreview?(text, piece) }
        displayedDraft = false
      } catch {
        if Task.isCancelled { return }
        if let stream {
          // The current segment is still in the splitter or at the head of
          // the queue. Retry only that phrase, never replay committed text.
          stream.close()
          self.stream = nil
          usingPhraseFallback = true
          onPreview?(text, "")
          continue
        }
        failure = error
        return
      }
    }
  }

  private func nextFrame(from start: Int) -> Data {
    let pcm = queue.first ?? splitter.buffer
    return pcm.subdata(in: start..<min(pcm.count, start + Wave.bytesPerSecond))
  }

  private func joined(_ piece: String) -> String {
    if piece.isEmpty { return text }
    return text.isEmpty ? piece : text + " " + piece
  }

  private func request(_ wav: Data) async throws -> String {
    var delay = 250
    while true {
      try Task.checkCancellation()
      do {
        return try await recognize(wav, language)
      } catch {
        var transient = error is RecognitionBusy
        #if SERVER_TESTS
          let code = (error as? URLError)?.code
          transient = transient || code == .networkConnectionLost || code == .cannotConnectToHost
        #endif
        guard transient && delay <= 2000 else { throw error }
        try await Task.sleep(for: .milliseconds(delay))
        delay *= 2
      }
    }
  }

  func finish(_ tail: Data) async throws -> String {
    guard !closed else { throw CancellationError() }
    append(tail)
    closed = true
    enqueue(splitter.finish())
    if let failure { throw failure }
    await worker?.value
    guard !cancelled else { throw CancellationError() }
    try Task.checkCancellation()
    if let failure { throw failure }
    return text
  }

  func cancel() {
    cancelled = true
    closed = true
    worker?.cancel()
    stream?.close()
    onPreview = nil
    queue.removeAll()
    queuedBytes = 0
    splitter = PauseSplitter()
    text = ""
    unconfirmed = ""
  }
}
