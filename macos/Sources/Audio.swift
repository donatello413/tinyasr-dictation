import AVFoundation
import Foundation

struct UserIssue: LocalizedError {
  let message: String
  init(_ message: String) { self.message = message }
  var errorDescription: String? { message }
}

enum Wave {
  static let rate = 16_000
  static let bytesPerSecond = rate * 2

  static func file(_ pcm: Data) -> Data {
    var bytes = Data()
    bytes.reserveCapacity(pcm.count + 44)
    func text(_ value: String) { bytes.append(contentsOf: value.utf8) }
    func number<T: FixedWidthInteger>(_ n: T) {
      var value = n.littleEndian
      withUnsafeBytes(of: &value) { bytes.append(contentsOf: $0) }
    }
    text("RIFF")
    number(UInt32(36 + pcm.count))
    text("WAVEfmt ")
    number(UInt32(16))
    number(UInt16(1))
    number(UInt16(1))
    number(UInt32(rate))
    number(UInt32(rate * 2))
    number(UInt16(2))
    number(UInt16(16))
    text("data")
    number(UInt32(pcm.count))
    bytes.append(pcm)
    return bytes
  }
}

struct AudioStatus {
  var level = 0.0
  var lastInput = ProcessInfo.processInfo.systemUptime
  var error: UserIssue?
}

// An instance belongs to one recording. AVAudioEngine calls append on its
// own thread. Hand off only converted samples, never AVAudioEngine's buffers.
final class AudioCapture {
  private let lock = NSLock()
  private let converter: AVAudioConverter
  private let output: AVAudioPCMBuffer
  private var unread = Data()
  private var received = false
  private var status = AudioStatus()
  private var ended = false

  init(input: AVAudioFormat) throws {
    guard input.sampleRate > 0, input.channelCount > 0,
      let format = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: Double(Wave.rate), channels: 1, interleaved: false),
      let converter = AVAudioConverter(from: input, to: format),
      let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)
    else { throw UserIssue("Проверьте устройство ввода звука.") }
    self.converter = converter
    self.output = output
    if input.channelCount > 1 { converter.downmix = true }
  }

  var snapshot: AudioStatus { lock.withLock { status } }

  // Swap out the PCM under the lock. Segmentation and recognition run outside the tap.
  func drain() -> Data {
    lock.withLock {
      defer { unread = Data() }
      return unread
    }
  }

  func append(_ buffer: AVAudioPCMBuffer) {
    lock.withLock {
      guard !ended, status.error == nil else { return }
      status.lastInput = ProcessInfo.processInfo.systemUptime
      convert(buffer)
    }
  }

  private func convert(_ buffer: AVAudioPCMBuffer?) {
    var supplied = false
    while true {
      output.frameLength = 0
      var error: NSError?
      let result = converter.convert(to: output, error: &error) { _, state in
        if let buffer, !supplied {
          supplied = true
          state.pointee = .haveData
          return buffer
        }
        state.pointee = buffer == nil ? .endOfStream : .noDataNow
        return nil
      }
      guard result != .error, let samples = output.int16ChannelData?[0] else {
        status.error = UserIssue("Ошибка преобразования аудио.")
        return
      }
      let count = Int(output.frameLength)
      if count > 0 {
        let data = UnsafeBufferPointer(start: samples, count: count)
        var peak = 0
        for s in data { peak = max(peak, abs(Int(s))) }
        status.level = min(1, sqrt(Double(peak) / 16_384))
        // The UI normally drains every 80 ms. Bound growth if the run loop stalls.
        guard unread.count + count * 2 <= 30 * Wave.bytesPerSecond else {
          status.error = UserIssue("Приложение не успевает принимать звук.")
          return
        }
        unread.append(UnsafeRawBufferPointer(data).bindMemory(to: UInt8.self))
        received = true
      }
      if result != .haveData || count == 0 { break }
    }
  }

  func finish(allowEmpty: Bool = false) throws -> Data {
    try lock.withLock {
      guard !ended else { throw UserIssue("Запись уже завершена.") }
      ended = true
      if status.error == nil { convert(nil) }
      if let error = status.error { throw error }
      guard received || allowEmpty else { throw UserIssue("Микрофон не передал звук.") }
      defer { unread = Data() }
      return unread
    }
  }
}

final class Microphone {
  private var session: (AVAudioEngine, AudioCapture)?
  var status: AudioStatus? { session?.1.snapshot }
  func drain() -> Data { session?.1.drain() ?? Data() }

  func start(inputUID: String) throws {
    let engine = AVAudioEngine()
    let node = engine.inputNode
    try AudioInput.select(inputUID, on: node)
    let format = node.outputFormat(forBus: 0)
    let capture = try AudioCapture(input: format)
    node.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
      capture.append(buffer)
    }
    do {
      engine.prepare()
      try engine.start()
      session = (engine, capture)
    } catch {
      node.removeTap(onBus: 0)
      engine.stop()
      throw UserIssue("Не удалось запустить микрофон. Проверьте устройство ввода.")
    }
  }

  @discardableResult
  func stop() -> AudioCapture? {
    guard let (engine, capture) = session else { return nil }
    session = nil
    engine.inputNode.removeTap(onBus: 0)
    engine.stop()
    return capture
  }
}
